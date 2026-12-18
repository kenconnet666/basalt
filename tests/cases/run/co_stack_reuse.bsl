// #release
// #not: wasm32（wasm 不能切栈（有栈协程））
// #output: stack reuse ok
// 同一线程连续运行、取消和嵌套时，回收的栈可以复用，仍然存活的栈不能被借走。
import builtin;
import std.core.co;
import std.core.mem;
import std.io;
import std.thread;

fn value(n: u32) u32 {
    co.yield_now() catch return n + 1;
    return n;
}

fn exercise() void {
    var a = co.spawn(.{}, value, .{11 as u32}) catch unreachable;
    const address = #int_from_ptr(a.fiber.!.stack.lo);
    a.resume();
    a.cancel();
    if (!a.is_done() or a.result() != 12) unreachable;
    a.deinit();

    var b = co.spawn(.{}, value, .{19 as u32}) catch unreachable;
    const active = #int_from_ptr(b.fiber.!.stack.lo);
    if (builtin.mode == .release and builtin.sanitize == .none and active != address) #panic("stack missed");
    b.resume();
    var c = co.spawn(.{}, value, .{33 as u32}) catch unreachable;
    if (#int_from_ptr(c.fiber.!.stack.lo) == active) #panic("active stack reused");
    c.cancel();
    if (!c.is_done()) unreachable;
    c.deinit();
    var d = co.spawn(.{ .stack_size = 128 * 1024 }, value, .{37 as u32}) catch unreachable;
    if (d.fiber.!.stack.size < 128 * 1024 or #int_from_ptr(d.fiber.!.stack.lo) == active) unreachable;
    d.resume();
    b.resume();
    d.resume();
    if (b.result() != 19 or d.result() != 37) unreachable;
    d.deinit();
    b.deinit();
}

pub fn main() void {
    var t = thread.spawn(mem.c_allocator(), .{}, exercise, .{}) catch unreachable;
    exercise();
    t.join();
    io.println("stack reuse ok");
}

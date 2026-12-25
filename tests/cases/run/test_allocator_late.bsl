// 测试正常结束了、它起的线程还在用测试分配器：停下来说清楚（原来报 “out of memory”）
// #test
// #not: wasm32（wasm32-wasip1 没有线程）
// #args: --test-threads=1
// #exit: 101
// #output: panic: a thread is still using this test's allocator after the test ended: join it before the test returns
import std.core.mem;
import std.core.testing;
import std.thread;

fn work(a: mem.Allocator) void {
    thread.sleep(.from_ms(50));
    mem.free(a, mem.alloc(a, u8, 16));
}

test "没等线程就结束" {
    @allow(.deinit) // 故意不等它
    const stray = try thread.spawn(mem.c_allocator(), .{}, work, .{testing.allocator()});
    _ = &stray;
}

test "后面的" {
    thread.sleep(.from_ms(2000));
}

// 崩在测试起的线程上：说得出是哪条测试在跑（线程自己不知道归谁：跑着的都列出来；std/diag/testing/runner.bsl）
// #not: wasm32（wasm32-wasip1 没有线程）
// #not: loongarch64（qemu-user 里经信号帧展开不了）
// #test
// #args: --test-threads=1
// #exit: 102
// #output: crash: access violation
// #output: 线程踩空
import std.core.testing;
import std.thread;

fn bad(at: usize) void {
    const p = #ptr_from_int(*volatile u32, at);
    p.* = 1;
}

test "线程踩空" {
    var t = try thread.spawn(testing.allocator(), .{}, bad, .{#black_box(16 as usize)});
    t.join();
}

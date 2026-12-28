// 测试起了线程就 panic 了：跳过了清理，那个线程还用着测试栈上的东西——栈留着，进程不跟着崩，别的测试照跑（std/diag/testing/runner.bsl）
// #not: wasm32（wasm32-wasip1 没有线程）
// #test
// #args: --test-threads=1
// #exit: 1
// #output: panic: 线程还没停
// #output: FAIL 起了线程就停
// #output: ok   别的照跑
// #output: 1 passed, 1 failed
import std.core.testing;
import std.core.time;
import std.thread;

const Shared = struct { spins: u32 = 0, room: [4096]u8 = #zero([4096]u8) };

fn busy(s: *Shared) void {
    const start = time.Instant.now();
    while (start.elapsed().ms() < 300) {
        _ = #atomic_rmw(&s.spins, .add, 1, .relaxed);
        s.room[(#atomic_load(&s.spins, .relaxed) % 4096) as usize] +%= 1;
    }
}

test "起了线程就停" {
    var s = Shared{};
    var t = try thread.spawn(testing.allocator(), .{}, busy, .{&s});
    if (#atomic_load(&s.spins, .relaxed) != 0xffff_ffff) #panic("线程还没停");
    t.join();
}

test "别的照跑" {
    thread.sleep(time.Duration.from_ms(400)); // 那个线程这时还在写它的栈
}

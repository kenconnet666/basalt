// 测试程序的运行器（build.md 第 3 节；std.core.diag.testing 里 basalt 写的）：几个测试同时跑、各自的输出攒着按测试的先后打，
// panic 的、漏了内存的只算那个测试失败（测试分配器每个测试一份），@serial 的等并行的都跑完再一个个跑
// #test
// 测的就是并行：线程数明写，不随机器的核数（模拟器常只有一个核）
// #args: --test-threads=4
// #exit: 1
// #output: 并行的两个碰上了
// #output: ok   并行 甲
// #output: ok   并行 乙
// #output: panic: 只有这个测试失败
// #output: FAIL panic 的测试
// #output: leak: 1 block (16 bytes) not freed
// #output: FAIL 漏了内存
// #output: ok   别的测试照跑[1]
// #output: ok   @serial 的单独跑
// #output: 6 passed, 2 failed
import std.io;
import std.core.mem;
import std.core.time;
import std.core.testing;

var arrived: u32 = 0; // 并行的两个测试到了几个
var running: u32 = 0; // 正在跑的不是 @serial 的测试

// 等另一个也到：并行跑时马上碰上；一个个跑时等不到（等 5 秒算失败，只防卡住）
fn meet() anyerror!void {
    _ = #atomic_rmw(&running, .add, 1, .seq_cst);
    _ = #atomic_rmw(&arrived, .add, 1, .seq_cst);
    const start = time.Instant.now();
    while (#atomic_load(&arrived, .seq_cst) < 2) {
        if (start.elapsed().secs() > 5) { _ = #atomic_rmw(&running, .sub, 1, .seq_cst); return error.never_met; };
    }
    _ = #atomic_rmw(&running, .sub, 1, .seq_cst);
}

test "并行 甲" {
    meet() catch |err| return err;
    io.println("并行的两个碰上了");
}

test "并行 乙" {
    meet() catch |err| return err;
}

test "panic 的测试" {
    #panic("只有这个测试失败");
}

test "漏了内存" {
    const a = testing.allocator();
    _ = mem.alloc(a, u8, 16) catch |err| return err;
}

test "别的测试照跑" for x in ([3]i32{ 1, 2, 3 }) {
    #expect(x > 0) catch |err| return err;
}

@tag(.serial)
test "@serial 的单独跑" {
    #expect(#atomic_load(&running, .seq_cst) == 0) catch |err| return err;
}

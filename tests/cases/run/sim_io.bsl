// 确定性模拟的 Io（std.md 第 3.3 节，io.SimIo）：虚拟时钟（睡一小时也是一下，run 里 Instant.now() 读虚拟的）、
// select 先到的那个每次一样、取消正在睡的、按种子打乱的先后同一个种子每次一样、注入故障
// #test
// #stage0: skip C++ 版的第 0 级不编这个用例用到的 std（io.SimIo 是自举以后加的）
// #output: 5 passed, 0 failed
import std.core.io;
import std.core.mem;
import std.core.testing;
import std.core.time;
import std.core.co;

fn hour(fs: io.Io) !u64 {
    const t0 = time.Instant.now();
    try fs.sleep(.from_secs(3600));
    return time.Instant.now().since(t0).ns;
}

test "虚拟时钟：睡一小时马上回来，Instant.now() 读虚拟的" {
    var sim = io.SimIo.init(testing.allocator(), .{});
    defer sim.deinit();
    const real = time.Instant.now();
    try #expect(try sim.run(hour, .{sim.io()}) == 3600 * 1_000_000_000);
    try #expect(real.elapsed().secs() < 5.0); // 真的时间没过多久
}

fn nap(fs: io.Io, ms: u64, tag: u32) io.Canceled!u32 {
    try fs.sleep(.from_ms(ms));
    return tag;
}

fn race(fs: io.Io, a: mem.Allocator) !void {
    const t0 = time.Instant.now();
    const slow = try io.future(fs, a, nap, .{ fs, 200 as u64, 1 as u32 });
    const fast = try io.future(fs, a, nap, .{ fs, 1 as u64, 2 as u32 });
    const pick = [_]io.Selectable{ slow.selectable(), fast.selectable() };
    try #expect(try io.select(fs, a, &pick) == 1);
    try #expect(time.Instant.now().since(t0).ns == 1_000_000); // 正好 1 ms 以后
    try #expect(try fast.wait() == 2);
    slow.cancel(); // 正在睡的马上醒
    try #expect_error(error.canceled, slow.wait());
    try #expect(time.Instant.now().since(t0).ns == 1_000_000);
}

test "select 和取消：先到的每次一样，时间是确定的" {
    const a = testing.allocator();
    var sim = io.SimIo.init(a, .{});
    defer sim.deinit();
    try sim.run(race, .{ sim.io(), a });
}

fn step(fs: io.Io, out: *[4]u8, n: *usize, tag: u8) void {
    fs.sleep(.from_ms(0)) catch {}; // 都到同一时刻：谁先跑看调度
    out[n.*] = tag;
    n.* += 1;
}

// 四个同时就绪的协程按什么先后跑完（记成 "abcd" 这样）
fn order(fs: io.Io, a: mem.Allocator) ![4]u8 {
    var out: [4]u8 = .{ 0, 0, 0, 0 };
    var n: usize = 0;
    const w = try io.future(fs, a, step, .{ fs, &out, &n, 'a' as u8 });
    const x = try io.future(fs, a, step, .{ fs, &out, &n, 'b' as u8 });
    const y = try io.future(fs, a, step, .{ fs, &out, &n, 'c' as u8 });
    const z = try io.future(fs, a, step, .{ fs, &out, &n, 'd' as u8 });
    w.wait();
    x.wait();
    y.wait();
    z.wait();
    return out;
}

fn run_order(seed: u64) ![4]u8 {
    const a = testing.allocator();
    var sim = io.SimIo.init(a, .{ .seed });
    defer sim.deinit();
    return sim.run(order, .{ sim.io(), a });
}

test "种子：0 是先来先跑，同一个种子每次一样" {
    const fifo = try run_order(0);
    try #expect(fifo[0..] == "abcd");
    var differs = false;
    for (1..20) |seed| {
        const first = try run_order(seed);
        const again = try run_order(seed);
        try #expect(again[0..] == first[0..]);
        if (first[0..] != "abcd") differs = true;
    }
    try #expect(differs); // 有的种子换了先后
}

fn faulty(fs: io.Io) !void {
    try io.write_file(fs, "basalt-sim-io.txt", "one");
    try #expect_error(error.no_space, io.write_file(fs, "basalt-sim-io.txt", "two"));
    try fs.delete("basalt-sim-io.txt");
}

test "注入故障：第二次写满了" {
    var sim = io.SimIo.init(testing.allocator(), .{});
    defer sim.deinit();
    sim.inject(.{ .op = .write, .path = "basalt-sim-io", .after = 1, .err = error.no_space });
    try sim.run(faulty, .{sim.io()});
}

async fn later(fs: io.Io) co.Task(u32) {
    await io.sleep_op(fs, .from_secs(10)) catch return 0;
    return 7;
}

test "无栈任务：await 的睡也用虚拟的时钟" {
    var sim = io.SimIo.init(testing.allocator(), .{});
    defer sim.deinit();
    const real = time.Instant.now();
    try #expect(sim.run(later, .{sim.io()}) == 7);
    try #expect(real.elapsed().secs() < 5.0);
}

// 确定性模拟的 Io（std.md 第 3.3 节，io.SimIo）：虚拟时钟（睡一小时也是一下，run 里 Instant.now() 读虚拟的）、
// select 先到的那个每次一样、取消正在睡的、按种子打乱的先后同一个种子每次一样、注入故障、内存里的文件系统（不碰磁盘）
// #test
// #output: 7 passed, 0 failed
import std.io;
import std.core.mem;
import std.core.testing;
import std.core.time;
import std.core.co;

fn hour(fs: io.Io) anyerror!u64 {
    const t0 = time.Instant.now();
    try fs.sleep(.from_secs(3600));
    return time.Instant.now().since(t0).ns;
}

test "虚拟时钟：睡一小时马上回来，Instant.now() 读虚拟的" {
    var sim = io.SimIo.init(testing.allocator(), .{});
    const run_checks: Fn() anyerror!void = || => {
        const real = time.Instant.now();
        try #expect((try sim.run(hour, .{sim.io()})) == 3600 * 1_000_000_000);
        try #expect(real.elapsed().secs() < 5.0); // 真的时间没过多久
    };
    const result = run_checks();
    sim.deinit();
    return result;
}

fn nap(fs: io.Io, ms: u64, tag: u32) io.Canceled!u32 {
    try fs.sleep(.from_ms(ms));
    return tag;
}

fn race(fs: io.Io, a: mem.Allocator) anyerror!void {
    const t0 = time.Instant.now();
    const slow = try io.future(fs, a, nap, .{ fs, 200 as u64, 1 as u32 });
    const fast = try io.future(fs, a, nap, .{ fs, 1 as u64, 2 as u32 });
    const pick = [_]io.Selectable{ slow.selectable(), fast.selectable() };
    try #expect((try io.select(fs, a, &pick)) == 1);
    try #expect(time.Instant.now().since(t0).ns == 1_000_000); // 正好 1 ms 以后
    try #expect((try fast.wait()) == 2);
    slow.cancel(); // 正在睡的马上醒
    try #expect_error(error.canceled, slow.wait());
    try #expect(time.Instant.now().since(t0).ns == 1_000_000);
}

test "select 和取消：先到的每次一样，时间是确定的" {
    const a = testing.allocator();
    var sim = io.SimIo.init(a, .{});
    sim.run(race, .{ sim.io(), a }) catch |cause| { sim.deinit(); return cause; };
    sim.deinit();
}

fn step(fs: io.Io, out: *[4]u8, n: *usize, tag: u8) void {
    fs.sleep(.from_ms(0)) catch {}; // 都到同一时刻：谁先跑看调度
    out[n.*] = tag;
    n.* += 1;
}

// 四个同时就绪的协程按什么先后跑完（记成 "abcd" 这样）
fn order(fs: io.Io, a: mem.Allocator) anyerror![4]u8 {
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

fn run_order(seed: u64) anyerror![4]u8 {
    const a = testing.allocator();
    var sim = io.SimIo.init(a, .{ .seed });
    const exit_value: anyerror![4]u8 = sim.run(order, .{ sim.io(), a });
    sim.deinit();
    return exit_value;
}

test "种子：0 是先来先跑，同一个种子每次一样" {
    const fifo = try run_order(0);
    try #expect(fifo[0..] == "abcd");
    var differs = false;
    for seed in [1..20) {
        const first = try run_order(seed);
        const again = try run_order(seed);
        try #expect(again[0..] == first[0..]);
        if (first[0..] != "abcd") differs = true;
    }
    try #expect(differs); // 有的种子换了先后
}

fn faulty(fs: io.Io) anyerror!void {
    try io.write_file(fs, "basalt-sim-io.txt", "one");
    try #expect_error(error.no_space, io.write_file(fs, "basalt-sim-io.txt", "two"));
    try fs.delete("basalt-sim-io.txt");
}

test "注入故障：第二次写满了" {
    var sim = io.SimIo.init(testing.allocator(), .{});
    sim.inject(.{ .op = .write, .path = "basalt-sim-io", .after = 1, .err = error.no_space });
    sim.run(faulty, .{sim.io()}) catch |cause| { sim.deinit(); return cause; };
    sim.deinit();
}

async fn later(fs: io.Io) co.Task(u32) {
    await io.sleep_op(fs, .from_secs(10)) catch return 0;
    return 7;
}

test "无栈任务：await 的睡也用虚拟的时钟" {
    var sim = io.SimIo.init(testing.allocator(), .{});
    const real = time.Instant.now();
    #expect(sim.run(later, .{sim.io()}) == 7) catch |cause| { sim.deinit(); return cause; };
    #expect(real.elapsed().secs() < 5.0) catch |cause| { sim.deinit(); return cause; };
    sim.deinit();
}

fn files(fs: io.Io, a: mem.Allocator, sim: *io.SimIo) anyerror!void {
    try #expect(sim.file_data("basalt-sim-data/config.json").! == "{}"); // put_file 放好的
    try fs.make_path("basalt-sim-data/logs");
    try io.write_file(fs, "basalt-sim-data/logs/a.txt", "hello");
    try io.write_file(fs, "basalt-sim-data\\logs\\..\\b.txt", "world"); // \ 和 .. 规范化
    const t = try io.read_file(fs, a, "basalt-sim-data/b.txt");
    #expect(t == "world") catch |cause| { mem.free(a, t); return cause; };
    const st = fs.stat("basalt-sim-data/logs/a.txt") catch |cause| { mem.free(a, t); return cause; };
    #expect(st.size == 5 and !st.is_dir) catch |cause| { mem.free(a, t); return cause; };
    const es = fs.read_dir(a, "basalt-sim-data") catch |cause| { mem.free(a, t); return cause; }; // 按名字排
    const run_files: Fn() anyerror!void = || => {
        try #expect(es.len == 3 and es[0].name == "b.txt" and es[1].name == "config.json" and es[2].name == "logs" and es[2].is_dir);
        try fs.rename("basalt-sim-data/logs", "basalt-sim-data/old"); // 目录连下面的一起挪
        try #expect(sim.file_data("basalt-sim-data/old/a.txt").! == "hello");
        try #expect_error(error.not_found, fs.stat("basalt-sim-data/logs/a.txt"));
        try #expect_error(error.not_empty, fs.delete("basalt-sim-data/old"));
        try fs.delete_tree(a, "basalt-sim-data/old");
        try #expect_error(error.not_found, fs.stat("basalt-sim-data/old"));
        const f = try fs.open("basalt-sim-data/b.txt", .{ .write = true, .append = true });
        try f.write_all(fs, "!");
        fs.close(f);
        try #expect(sim.file_data("basalt-sim-data/b.txt").! == "world!");
        try #expect_error(error.not_found, fs.open("basalt-sim-data/none/x.txt", .{ .write = true, .create = true }));
    };
    const result = run_files();
    io.free_dir(a, es);
    mem.free(a, t);
    return result;
}

test "内存里的文件系统：读写、目录、改名、删除，不碰磁盘" {
    const a = testing.allocator();
    var sim = io.SimIo.init(a, .{});
    sim.put_file("basalt-sim-data/config.json", "{}");
    sim.run(files, .{ sim.io(), a, &sim }) catch |cause| { sim.deinit(); return cause; };
    #expect_error(error.not_found, io.blocking().stat("basalt-sim-data")) catch |cause| { sim.deinit(); return cause; }; // 真的磁盘上没有
    sim.deinit();
}

fn holder(fs: io.Io) anyerror!void {
    const f = try fs.open("lock.txt", .{});
    f.lock(fs, .exclusive) catch |cause| { fs.close(f); return cause; };
    fs.sleep(.from_ms(5)) catch |cause| { fs.close(f); return cause; };
    f.unlock(fs);
    fs.close(f);
}

fn waiter(fs: io.Io) anyerror!u64 {
    const t0 = time.Instant.now();
    try fs.sleep(.from_ms(1)); // 等 holder 先拿到
    const f = try fs.open("lock.txt", .{});
    #expect(!f.try_lock(fs, .shared)) catch |cause| { fs.close(f); return cause; };
    f.lock(fs, .exclusive) catch |cause| { fs.close(f); return cause; }; // 等到 holder 放掉
    f.unlock(fs);
    const outcome: anyerror!u64 = time.Instant.now().since(t0).ns;
    fs.close(f);
    return outcome;
}

fn locks(fs: io.Io, a: mem.Allocator) anyerror!u64 {
    const h = try io.future(fs, a, holder, .{fs});
    const w = try io.future(fs, a, waiter, .{fs});
    try h.wait();
    return w.wait();
}

test "文件锁：等的协程在拿着的放掉时醒（虚拟的 5 ms）" {
    const a = testing.allocator();
    var sim = io.SimIo.init(a, .{});
    sim.put_file("lock.txt", "x");
    #expect((sim.run(locks, .{ sim.io(), a }) catch |cause| { sim.deinit(); return cause; }) == 5_000_000) catch |cause| { sim.deinit(); return cause; };
    sim.deinit();
}

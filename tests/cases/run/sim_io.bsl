// 确定性模拟的 Io（std.md 第 3.3 节，io.SimIo）：虚拟时钟（睡一小时也是一下，run 里 Instant.now() 读虚拟的）、
// select 先到的那个每次一样、取消正在睡的、按种子打乱的先后同一个种子每次一样、注入故障、内存里的文件系统（不碰磁盘）
// #test
// #output: 7 passed, 0 failed
import std.io;
import std.core.mem;
import std.core.testing;
import std.core.time;

fn hour(fs: io.Io) !u64 {
    const t0 = time.Instant.now();
    try fs.sleep(.from_secs(3600));
    return time.Instant.now().since(t0).ns;
}

test "虚拟时钟：睡一小时马上回来，Instant.now() 读虚拟的" {
    var sim = io.SimIo.init(testing.allocator(), .{});
    defer sim.deinit();
    const real = time.Instant.now();
    try #expect((try sim.run(hour, .{sim.io()})) == 3600 * 1_000_000_000);
    try #expect(real.elapsed().secs() < 5.0); // 真的时间没过多久
}

fn nap(fs: io.Io, ms: u64, tag: u32) !u32 {
    try fs.sleep(.from_ms(ms));
    return tag;
}

fn race(fs: io.Io, a: mem.Allocator) !void {
    const t0 = time.Instant.now();
    const slow = try io.future(fs, a, nap, .{ fs, 200 as u64, 1 as u32 });
    const fast = try io.future(fs, a, nap, .{ fs, 1 as u64, 2 as u32 });
    const pick = [_]io.Selectable{ slow.selectable(), fast.selectable() };
    try #expect((io.select(fs, a, &pick)) == 1);
    try #expect(time.Instant.now().since(t0).ns == 1_000_000); // 正好 1 ms 以后
    try #expect((try fast.wait()) == 2);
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
    for seed in [1..20) {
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

@allow(.deinit) fn files(fs: io.Io, a: mem.Allocator, sim: *io.SimIo) !void {
    try #expect(sim.file_data("basalt-sim-data/config.json").! == "{}"); // put_file 放好的
    try fs.make_path("basalt-sim-data/logs");
    try io.write_file(fs, "basalt-sim-data/logs/a.txt", "hello");
    try io.write_file(fs, "basalt-sim-data\\logs\\..\\b.txt", "world"); // \ 和 .. 规范化
    const t = try io.read_file(fs, a, "basalt-sim-data/b.txt");
    defer mem.free(a, t);
    try #expect(t == "world");
    const st = try fs.stat("basalt-sim-data/logs/a.txt");
    try #expect(st.size == 5 and !st.is_dir);
    const es = try fs.read_dir(a, "basalt-sim-data"); // 按名字排
    defer io.free_dir(a, es);
    try #expect(es.len == 3 and es[0].name == "b.txt" and es[1].name == "config.json" and es[2].name == "logs" and es[2].is_dir);
    const real = try fs.real_path(a, "basalt-sim-data/./logs/../b.txt"); // 模拟的树里没有链接：规整过的就是
    defer mem.free(a, real);
    try #expect(real == "basalt-sim-data/b.txt");
    try #expect_error(error.not_found, fs.real_path(a, "basalt-sim-data/nowhere"));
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
}

test "内存里的文件系统：读写、目录、改名、删除，不碰磁盘" {
    const a = testing.allocator();
    var sim = io.SimIo.init(a, .{});
    defer sim.deinit();
    sim.put_file("basalt-sim-data/config.json", "{}");
    try sim.run(files, .{ sim.io(), a, &sim });
    try #expect_error(error.not_found, io.blocking().stat("basalt-sim-data")); // 真的磁盘上没有
}

fn holder(fs: io.Io) !void {
    const f = try fs.open("lock.txt", .{});
    defer fs.close(f);
    try f.lock(fs, .exclusive);
    try fs.sleep(.from_ms(5));
    f.unlock(fs);
}

fn waiter(fs: io.Io) !u64 {
    const t0 = time.Instant.now();
    try fs.sleep(.from_ms(1)); // 等 holder 先拿到
    const f = try fs.open("lock.txt", .{});
    defer fs.close(f);
    try #expect(!f.try_lock(fs, .shared));
    try f.lock(fs, .exclusive); // 等到 holder 放掉
    f.unlock(fs);
    return time.Instant.now().since(t0).ns;
}

fn locks(fs: io.Io, a: mem.Allocator) !u64 {
    const h = try io.future(fs, a, holder, .{fs});
    const w = try io.future(fs, a, waiter, .{fs});
    try h.wait();
    return w.wait();
}

test "文件锁：等的协程在拿着的放掉时醒（虚拟的 5 ms）" {
    const a = testing.allocator();
    var sim = io.SimIo.init(a, .{});
    defer sim.deinit();
    sim.put_file("lock.txt", "x");
    try #expect((try sim.run(locks, .{ sim.io(), a })) == 5_000_000);
}

test "不在 run 里也能读写内存里的文件：先摆好、跑完再看" {
    const a = testing.allocator();
    var sim = io.SimIo.init(a, .{});
    defer sim.deinit();
    sim.put_file("in.txt", "hello");
    const got = try io.read_file(sim.io(), a, "in.txt");
    defer mem.free(a, got);
    try io.write_file(sim.io(), "out.txt", got);
    try #expect(got == "hello" and sim.file_data("out.txt").! == "hello");
}
// #not: wasm32（wasm 不能切栈（有栈协程）；放在最后：上面的行号不变）

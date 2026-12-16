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
    fs.sleep(.from_secs(3600)) catch |cause| return cause;
    return time.Instant.now().since(t0).ns;
}

test "虚拟时钟：睡一小时马上回来，Instant.now() 读虚拟的" {
    var sim = io.SimIo.init(testing.allocator(), .{});
    const failed_with: ?anyerror = finish: {
        const real = time.Instant.now();
        #expect((sim.run(hour, .{sim.io()}) catch |cause| break :finish cause) == 3600 * 1_000_000_000) catch |cause| break :finish cause;
        #expect(real.elapsed().secs() < 5.0) catch |cause| break :finish cause; // 真的时间没过多久
        break :finish null;
    };
    sim.deinit();
    if (failed_with) |failure| return failure;
}

fn nap(fs: io.Io, ms: u64, tag: u32) io.Canceled!u32 {
    fs.sleep(.from_ms(ms)) catch |cause| return cause;
    return tag;
}

fn race(fs: io.Io, a: mem.Allocator) anyerror!void {
    const t0 = time.Instant.now();
    const slow = io.future(fs, a, nap, .{ fs, 200 as u64, 1 as u32 }) catch |cause| return cause;
    const fast = io.future(fs, a, nap, .{ fs, 1 as u64, 2 as u32 }) catch |cause| return cause;
    const pick = [_]io.Selectable{ slow.selectable(), fast.selectable() };
    #expect((io.select(fs, a, &pick) catch |cause| return cause) == 1) catch |cause| return cause;
    #expect(time.Instant.now().since(t0).ns == 1_000_000) catch |cause| return cause; // 正好 1 ms 以后
    #expect((fast.wait() catch |cause| return cause) == 2) catch |cause| return cause;
    slow.cancel(); // 正在睡的马上醒
    #expect_error(error.canceled, slow.wait()) catch |cause| return cause;
    #expect(time.Instant.now().since(t0).ns == 1_000_000) catch |cause| return cause;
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
    const w = io.future(fs, a, step, .{ fs, &out, &n, 'a' as u8 }) catch |cause| return cause;
    const x = io.future(fs, a, step, .{ fs, &out, &n, 'b' as u8 }) catch |cause| return cause;
    const y = io.future(fs, a, step, .{ fs, &out, &n, 'c' as u8 }) catch |cause| return cause;
    const z = io.future(fs, a, step, .{ fs, &out, &n, 'd' as u8 }) catch |cause| return cause;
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
    const fifo = run_order(0) catch |cause| return cause;
    #expect(fifo[0..] == "abcd") catch |cause| return cause;
    var differs = false;
    for (1..20) |seed| {
        const first = run_order(seed) catch |cause| return cause;
        const again = run_order(seed) catch |cause| return cause;
        #expect(again[0..] == first[0..]) catch |cause| return cause;
        if (first[0..] != "abcd") differs = true;
    }
    #expect(differs) catch |cause| return cause; // 有的种子换了先后
}

fn faulty(fs: io.Io) anyerror!void {
    io.write_file(fs, "basalt-sim-io.txt", "one") catch |cause| return cause;
    #expect_error(error.no_space, io.write_file(fs, "basalt-sim-io.txt", "two")) catch |cause| return cause;
    fs.delete("basalt-sim-io.txt") catch |cause| return cause;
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
    const failed_with: ?anyerror = finish: {
        const real = time.Instant.now();
        #expect(sim.run(later, .{sim.io()}) == 7) catch |cause| break :finish cause;
        #expect(real.elapsed().secs() < 5.0) catch |cause| break :finish cause;
        break :finish null;
    };
    sim.deinit();
    if (failed_with) |failure| return failure;
}

fn files(fs: io.Io, a: mem.Allocator, sim: *io.SimIo) anyerror!void {
    #expect(sim.file_data("basalt-sim-data/config.json").? == "{}") catch |cause| return cause; // put_file 放好的
    fs.make_path("basalt-sim-data/logs") catch |cause| return cause;
    io.write_file(fs, "basalt-sim-data/logs/a.txt", "hello") catch |cause| return cause;
    io.write_file(fs, "basalt-sim-data\\logs\\..\\b.txt", "world") catch |cause| return cause; // \ 和 .. 规范化
    const t = io.read_file(fs, a, "basalt-sim-data/b.txt") catch |cause| return cause;
    #expect(t == "world") catch |cause| { mem.free(a, t); return cause; };
    const st = fs.stat("basalt-sim-data/logs/a.txt") catch |cause| { mem.free(a, t); return cause; };
    #expect(st.size == 5 and !st.is_dir) catch |cause| { mem.free(a, t); return cause; };
    const es = fs.read_dir(a, "basalt-sim-data") catch |cause| { mem.free(a, t); return cause; }; // 按名字排
    const failed_with: ?anyerror = finish: {
        #expect(es.len == 3 and es[0].name == "b.txt" and es[1].name == "config.json" and es[2].name == "logs" and es[2].is_dir) catch |cause| break :finish cause;
        fs.rename("basalt-sim-data/logs", "basalt-sim-data/old") catch |cause| break :finish cause; // 目录连下面的一起挪
        #expect(sim.file_data("basalt-sim-data/old/a.txt").? == "hello") catch |cause| break :finish cause;
        #expect_error(error.not_found, fs.stat("basalt-sim-data/logs/a.txt")) catch |cause| break :finish cause;
        #expect_error(error.not_empty, fs.delete("basalt-sim-data/old")) catch |cause| break :finish cause;
        fs.delete_tree(a, "basalt-sim-data/old") catch |cause| break :finish cause;
        #expect_error(error.not_found, fs.stat("basalt-sim-data/old")) catch |cause| break :finish cause;
        const f = fs.open("basalt-sim-data/b.txt", .{ .write = true, .append = true }) catch |cause| break :finish cause;
        f.write_all(fs, "!") catch |cause| break :finish cause;
        fs.close(f);
        #expect(sim.file_data("basalt-sim-data/b.txt").? == "world!") catch |cause| break :finish cause;
        #expect_error(error.not_found, fs.open("basalt-sim-data/none/x.txt", .{ .write = true, .create = true })) catch |cause| break :finish cause;
        break :finish null;
    };
    io.free_dir(a, es);
    mem.free(a, t);
    if (failed_with) |failure| return failure;
}

test "内存里的文件系统：读写、目录、改名、删除，不碰磁盘" {
    const a = testing.allocator();
    var sim = io.SimIo.init(a, .{});
    const failed_with: ?anyerror = finish: {
        sim.put_file("basalt-sim-data/config.json", "{}");
        sim.run(files, .{ sim.io(), a, &sim }) catch |cause| break :finish cause;
        #expect_error(error.not_found, io.blocking().stat("basalt-sim-data")) catch |cause| break :finish cause; // 真的磁盘上没有
        break :finish null;
    };
    sim.deinit();
    if (failed_with) |failure| return failure;
}

fn holder(fs: io.Io) anyerror!void {
    const f = fs.open("lock.txt", .{}) catch |cause| return cause;
    const failed_with: ?anyerror = finish: {
        f.lock(fs, .exclusive) catch |cause| break :finish cause;
        fs.sleep(.from_ms(5)) catch |cause| break :finish cause;
        f.unlock(fs);
        break :finish null;
    };
    fs.close(f);
    if (failed_with) |failure| return failure;
}

fn waiter(fs: io.Io) anyerror!u64 {
    const t0 = time.Instant.now();
    fs.sleep(.from_ms(1)) catch |cause| return cause; // 等 holder 先拿到
    const f = fs.open("lock.txt", .{}) catch |cause| return cause;
    const outcome: anyerror!u64 = finish: {
        #expect(!f.try_lock(fs, .shared)) catch |cause| break :finish cause;
        f.lock(fs, .exclusive) catch |cause| break :finish cause; // 等到 holder 放掉
        f.unlock(fs);
        break :finish time.Instant.now().since(t0).ns;
    };
    fs.close(f);
    return outcome;
}

fn locks(fs: io.Io, a: mem.Allocator) anyerror!u64 {
    const h = io.future(fs, a, holder, .{fs}) catch |cause| return cause;
    const w = io.future(fs, a, waiter, .{fs}) catch |cause| return cause;
    h.wait() catch |cause| return cause;
    return w.wait();
}

test "文件锁：等的协程在拿着的放掉时醒（虚拟的 5 ms）" {
    const a = testing.allocator();
    var sim = io.SimIo.init(a, .{});
    const failed_with: ?anyerror = finish: {
        sim.put_file("lock.txt", "x");
        #expect((sim.run(locks, .{ sim.io(), a }) catch |cause| break :finish cause) == 5_000_000) catch |cause| break :finish cause;
        break :finish null;
    };
    sim.deinit();
    if (failed_with) |failure| return failure;
}

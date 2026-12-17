// 文件监视（std.md 第 3.3 节，std/core/io/watch.bsl）：递归地监视一个目录，新建、修改、改名、子目录里新建、删除都报到；
// #only: windows, linux, android
// 同样的代码在阻塞版（写文件的在另一个线程）和事件版（另一个协程）上跑
// #test
// #output: ok   阻塞版
// #output: ok   事件版
// #output: 2 passed, 0 failed
import std.io;
import std.core.fmt;
import std.core.mem;
import std.core.testing;

const Seen = struct {
    created_a: bool = false,
    modified: bool = false,
    renamed_from_a: bool = false,
    renamed_to_b: bool = false,
    created_sub: bool = false,
    created_c: bool = false,
    deleted_b: bool = false,
    sub_ready: io.Event = .{}, // 看到 sub 建好了（Linux 上它的监视这时已经补上）：写的一方再往里建文件
};

fn writer(fs: io.Io, dir: []const u8, seen: *Seen) void {
    write_steps(fs, dir, seen) catch {};
}

fn write_steps(fs: io.Io, dir: []const u8, seen: *Seen) anyerror!void {
    var buf: [256]u8 = undefined;
    const a = try path(&buf, dir, "a.txt");
    try io.write_file(fs, a, "one");
    var f = try fs.open(a, .{ .write = true, .append = true });
    try f.write_all(fs, " two");
    f.close(fs);
    var buf2: [256]u8 = undefined;
    const b = try path(&buf2, dir, "b.txt");
    try fs.rename(a, b);
    var buf3: [256]u8 = undefined;
    try fs.make_dir(try path(&buf3, dir, "sub"));
    seen.sub_ready.wait(fs);
    var buf4: [256]u8 = undefined;
    try io.write_file(fs, try path(&buf4, dir, "sub/c.txt"), "c");
    try fs.delete(b);
    var buf5: [256]u8 = undefined;
    try io.write_file(fs, try path(&buf5, dir, "done.txt"), "");
}

fn path(buf: *[256]u8, dir: []const u8, name: []const u8) anyerror![]const u8 {
    return fmt.buf_print(buf, $"{dir}/{name}");
}

// 收拾临时目录（开始前也收拾一遍：上次被杀掉时留下的 sub 会让写的一方建不了它、一直等）
fn clean(fs: io.Io, dir: []const u8) void {
    var buf: [256]u8 = undefined;
    for name in ([_][]const u8{ "sub/c.txt", "sub", "a.txt", "b.txt", "done.txt" }) {
        fs.delete(path(&buf, dir, name) catch return) catch {};
    }
    fs.delete(dir) catch {};
}

fn exercise(fs: io.Io, a: mem.Allocator, dir: []const u8) anyerror!void {
    fs.make_dir("basalt-out") catch {}; // 临时目录放在 basalt-out 下面（已经被 git 忽略）
    clean(fs, dir);
    fs.make_dir(dir) catch {};
    var w = try io.Watcher.init(fs, a, dir, .{ .recursive = true });
    var seen: Seen = .{};
    var g = io.Group.init(fs, a);
    g.spawn(writer, .{ fs, dir, &seen }) catch |err| { w.deinit(fs); return err; };
    while (true) {
        const c = w.next(fs) catch |err| { w.deinit(fs); return err; };
        if (c.kind == .created and c.path == "done.txt") break;
        if (c.kind == .created and c.path == "a.txt") seen.created_a = true;
        if (c.kind == .modified and (c.path == "a.txt" or c.path == "b.txt")) seen.modified = true;
        if (c.kind == .renamed_from and c.path == "a.txt") seen.renamed_from_a = true;
        if (c.kind == .renamed_to and c.path == "b.txt") seen.renamed_to_b = true;
        if (c.kind == .created and c.path == "sub") {
            seen.created_sub = true;
            seen.sub_ready.set(fs);
        }
        if (c.kind == .created and c.path == "sub/c.txt") seen.created_c = true;
        if (c.kind == .deleted and c.path == "b.txt") seen.deleted_b = true;
    }
    g.wait();
    #expect(seen.created_a and seen.modified and seen.renamed_from_a and seen.renamed_to_b) catch |err| { w.deinit(fs); return err; };
    #expect(seen.created_sub and seen.created_c and seen.deleted_b) catch |err| { w.deinit(fs); return err; };
    clean(fs, dir);
    w.deinit(fs);
}

test "阻塞版" {
    try exercise(io.blocking(), testing.allocator(), "basalt-out/watch_blocking.tmp");
}

fn evented_main(ev: *io.Evented, a: mem.Allocator, failed: *bool) void {
    exercise(ev.io(), a, "basalt-out/watch_evented.tmp") catch {
        failed.* = true;
    };
}

test "事件版" {
    const a = testing.allocator();
    var ev = try io.Evented.init(a, .{});
    var failed = false;
    ev.run(evented_main, .{ &ev, a, &failed });
    #expect(!failed) catch |err| { ev.deinit(); return err; };
    ev.deinit();
}

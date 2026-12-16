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
    const a = path(&buf, dir, "a.txt") catch |err| return err;
    io.write_file(fs, a, "one") catch |err| return err;
    var f = fs.open(a, .{ .write = true, .append = true }) catch |err| return err;
    f.write_all(fs, " two") catch |err| return err;
    f.close(fs);
    var buf2: [256]u8 = undefined;
    const b = path(&buf2, dir, "b.txt") catch |err| return err;
    fs.rename(a, b) catch |err| return err;
    var buf3: [256]u8 = undefined;
    fs.make_dir(path(&buf3, dir, "sub") catch |err| return err) catch |err| return err;
    seen.sub_ready.wait(fs);
    var buf4: [256]u8 = undefined;
    io.write_file(fs, path(&buf4, dir, "sub/c.txt") catch |err| return err, "c") catch |err| return err;
    fs.delete(b) catch |err| return err;
    var buf5: [256]u8 = undefined;
    io.write_file(fs, path(&buf5, dir, "done.txt") catch |err| return err, "") catch |err| return err;
}

fn path(buf: *[256]u8, dir: []const u8, name: []const u8) anyerror![]const u8 {
    return fmt.buf_print(buf, $"{dir}/{name}");
}

// 收拾临时目录（开始前也收拾一遍：上次被杀掉时留下的 sub 会让写的一方建不了它、一直等）
fn clean(fs: io.Io, dir: []const u8) void {
    var buf: [256]u8 = undefined;
    for ([_][]const u8{ "sub/c.txt", "sub", "a.txt", "b.txt", "done.txt" }) |name| {
        fs.delete(path(&buf, dir, name) catch return) catch {};
    }
    fs.delete(dir) catch {};
}

fn exercise(fs: io.Io, a: mem.Allocator, dir: []const u8) anyerror!void {
    fs.make_dir("basalt-out") catch {}; // 临时目录放在 basalt-out 下面（已经被 git 忽略）
    clean(fs, dir);
    fs.make_dir(dir) catch {};
    var w = io.Watcher.init(fs, a, dir, .{ .recursive = true }) catch |err| return err;
    const failed_with: ?anyerror = finish: {
        var seen: Seen = .{};
        var g = io.Group.init(fs, a);
        g.spawn(writer, .{ fs, dir, &seen }) catch |err| break :finish err;
        while (true) {
            const c = w.next(fs) catch |err| break :finish err;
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
        #expect(seen.created_a and seen.modified and seen.renamed_from_a and seen.renamed_to_b) catch |err| break :finish err;
        #expect(seen.created_sub and seen.created_c and seen.deleted_b) catch |err| break :finish err;
        clean(fs, dir);
        break :finish null;
    };
    w.deinit(fs);
    if (failed_with) |failure| return failure;
}

test "阻塞版" {
    exercise(io.blocking(), testing.allocator(), "basalt-out/watch_blocking.tmp") catch |err| return err;
}

fn evented_main(ev: *io.Evented, a: mem.Allocator, failed: *bool) void {
    exercise(ev.io(), a, "basalt-out/watch_evented.tmp") catch {
        failed.* = true;
    };
}

test "事件版" {
    const a = testing.allocator();
    var ev = io.Evented.init(a, .{}) catch |err| return err;
    var failed = false;
    ev.run(evented_main, .{ &ev, a, &failed });
    #expect(!failed) catch |err| { ev.deinit(); return err; };
    ev.deinit();
}

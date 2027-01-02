// 子进程的标准流接到开着的文件上（shell 的 > 和 <）、标准错误跟着标准输出走（2>&1）、两个程序串起来，都不经过 shell（2027-01-02）。
// 文件从这边读到、写到的地方接着。Windows 上事件循环打开的文件是 overlapped 的，孩子照普通的写会失败：换一个普通的句柄给它
// #not: wasm32, runner
// #output: blocking: head out err tail
// #output: blocking: apples pears
// #output: evented: head out err tail
// #output: evented: apples pears
// #output: together: out err | 0
// #output: to a file: 0 0 out err
// #output: swapped: out=e err=o
// #output: piped: first second third
// #output: detached: head hi
import std.core.collections.{List};
import std.core.mem;
import std.io;
import std.io.process;

fn words(@arena a: mem.Allocator, s: []const u8) []const u8 {
    var got = List(u8).init(a);
    for w in s.split_whitespace() {
        if (got.items.len != 0) got.push(' ');
        got.append_slice(w);
    }
    return got.items;
}

fn both(fs: io.Io, @arena a: mem.Allocator, dir: *io.TempDir, name: []const u8) !void {
    const path = dir.file(a, name);
    const log = try fs.create(path);
    defer log.close(fs);
    try log.write_all(fs, "head\n");
    var child = try process.spawn(fs, .{
        ..process.shell("echo out&& echo err 1>&2"), .stdout = .{ .file = log }, .stderr = .stdout
    });
    _ = child.wait(fs);
    const more = try fs.open(path, .{ .append = true }); // 接着追加的
    defer more.close(fs);
    var last = try process.spawn(fs, .{ ..process.shell("echo tail"), .stdout = .{ .file = more } });
    _ = last.wait(fs);
    io.println($"{name}: {words(a, try io.read_file(fs, a, path))}");

    const list = dir.file(a, "list");
    try io.write_file(fs, list, "a\npears\napples\n");
    const from = try fs.open(list, .{});
    defer from.close(fs);
    var first: [2]u8 = undefined;
    try from.read_exact(fs, &first); // 读掉头一行，剩下的给它
    const r = try process.run(fs, a, .{ .argv = &.{"sort"}, .stdin = .{ .file = from } });
    io.println($"{name}: {words(a, r.stdout)}");
}

pub fn main() !void {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();
    if ((try process.args(a)).list.len > 1) { // 两个输出换着接
        var child = try process.spawn(io.blocking(), .{
            ..process.shell("echo o&& echo e 1>&2"), .stdout = .{ .file = io.std_file(.stderr) }, .stderr = .{ .file = io.std_file(.stdout) }
        });
        _ = child.wait(io.blocking());
        return;
    }
    var dir = try io.TempDir.create(a, "to-file");
    defer dir.deinit();
    try both(io.blocking(), a, &dir, "blocking");
    try io.run(|fs| => {
        try both(fs, a, &dir, "evented");
        const r = try process.run(fs, a, .{ ..process.shell("echo out&& echo err 1>&2"), .stderr = .stdout });
        io.println($"together: {words(a, r.stdout)} | {r.stderr.len}");
        const path = dir.file(a, "run");
        const f = try fs.create(path);
        defer f.close(fs);
        const q = try process.run(fs, a, .{
            ..process.shell("echo out&& echo err 1>&2"), .stdout = .{ .file = f }, .stderr = .stdout
        }, .{ .timeout = .from_secs(30) });
        io.println($"to a file: {q.stdout.len} {q.stderr.len} {words(a, try io.read_file(fs, a, path))}");
        const s = try process.run(fs, a, .{ .argv = &.{ (try process.exe_path(a)).!, "swap" } });
        io.println($"swapped: out={words(a, s.stdout)} err={words(a, s.stderr)}");
        var one = try process.spawn(fs, .{ ..process.shell("echo third&& echo first&& echo second"), .stdout = .pipe });
        const two = try process.run(fs, a, .{ .argv = &.{"sort"}, .stdin = .{ .file = one.stdout.! } });
        one.stdout.!.close(fs);
        _ = one.wait(fs);
        io.println($"piped: {words(a, two.stdout)}");
        const log = try fs.create(dir.file(a, "log")); // 后台的服务把日志写在文件里，循环里打开的也行
        defer log.close(fs);
        try log.write_all(fs, "head\n");
        try process.spawn_detached(.{
            ..process.shell("echo hi"), .stdin = .ignore, .stdout = .{ .file = log }, .stderr = .stdout
        });
        for _ in [0..200) {
            if (words(a, try io.read_file(fs, a, dir.file(a, "log"))).ends_with("hi")) break;
            try fs.sleep(.from_ms(50));
        }
        io.println($"detached: {words(a, try io.read_file(fs, a, dir.file(a, "log")))}");
    });
}

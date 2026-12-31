// 事件版里许多协程抢同一个文件的锁：等到锁的那些不能把循环弄坏（Windows 上原来往完成端口投了一个指着旧栈的包，
// 服务里几个请求同时改一个文件就崩），一个个来，加的数不丢
// #output: 48
// #not: wasm32（WASI 没有文件锁）
import std.io;
import std.core.mem;
import std.core.fmt;
import std.heap;

pub fn main() !void {
    try io.run(|fs| => {
        const a = heap.gpa();
        var tmp = try io.TempDir.create(a, "file-lock");
        defer tmp.deinit();
        const path = tmp.file(a, "count");
        defer mem.free(a, path);
        try io.write_file(fs, path, "0");
        var group = io.Group.init(fs, a);
        defer group.deinit();
        for _ in [0..48) { try group.spawn(|| => add_one(fs, a, path)); }
        try group.join();
        const text = try io.read_file(fs, a, path);
        defer mem.free(a, text);
        io.println(text);
    });
}

fn add_one(fs: io.Io, a: mem.Allocator, path: []const u8) !void {
    const f = try fs.open(path, .{ .read = true, .write = true });
    defer f.close(fs);
    try f.lock(fs, .exclusive);
    defer f.unlock(fs);
    var buf: [16]u8 = undefined;
    const n = try f.read_at(fs, &buf, 0);
    const next = fmt.alloc_print(a, $"{try fmt.parse_int(u32, buf[0..n]) + 1}");
    defer mem.free(a, next);
    _ = try f.write_at(fs, next, 0);
}

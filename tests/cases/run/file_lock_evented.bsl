// 事件版里许多协程抢同一个文件的锁：等到锁的那些不能把循环弄坏（Windows 上原来往完成端口投了一个指着旧栈的包，
// 服务里几个请求同时改一个文件就崩），一个个来，加的数不丢
// 等的人比常驻线程多得多、拿着锁的那个还要落盘和改名也走得动；等着的能取消
// #output: 120
// #output: canceled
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
        for _ in [0..120) { try group.spawn(|| => add_one(fs, a, path)); }
        try group.join();
        const text = try io.read_file(fs, a, path);
        defer mem.free(a, text);
        io.println(text);

        const f = try fs.create(path);
        defer f.close(fs);
        try f.lock(fs, .exclusive);
        var late = io.Group.init(fs, a);
        defer late.deinit();
        try late.spawn(|| => {
            const other = try fs.open(path, .{ .write = true });
            defer other.close(fs);
            other.lock(fs, .exclusive) catch |e| { io.println($"{e}"); return; };
            io.println("locked");
        });
        try fs.sleep(.from_ms(20));
        late.cancel();
        late.wait();
    });
}

fn add_one(fs: io.Io, a: mem.Allocator, path: []const u8) !void {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const near = arena.allocator();
    const f = try fs.create(fmt.alloc_print(near, $"{path}.lock"));
    defer f.close(fs);
    try f.lock(fs, .exclusive);
    defer f.unlock(fs);
    const n = try fmt.parse_int(u32, try io.read_file(fs, near, path));
    try io.write_atomic(fs, near, path, fmt.alloc_print(near, $"{n + 1}"));
}

// io.run 写的程序哪个目标都能跑：有协程的是事件循环，WebAssembly 换不了栈、照阻塞的做（2027-01-02：以前链接器说 undefined symbol:
// epoll_ctl）；要并发的（Group.spawn）那里给 error.unsupported，自己决定怎么办
// #output: wrote and read: hello
// #output: slept
// #output: 6
import std.core.mem;
import std.io;

fn add(fs: io.Io, to: *u32, n: u32) !void {
    try fs.sleep(.from_ms(1));
    to.* += n;
}

pub fn main() !void {
    var tmp = try io.TempDir.create(mem.c_allocator(), "anywhere");
    defer tmp.deinit();
    const path = tmp.file(mem.c_allocator(), "x.txt");
    defer mem.free(mem.c_allocator(), path);
    try io.run(|fs| => {
        try io.write_file(fs, path, "hello");
        const got = try io.read_file(fs, mem.c_allocator(), path);
        defer mem.free(mem.c_allocator(), got);
        io.println($"wrote and read: {got}");
        try fs.sleep(.from_ms(2));
        io.println("slept");
        var sum: u32 = 0;
        var g = io.Group.init(fs, mem.c_allocator());
        defer g.deinit();
        for n in [1 as u32..4) { g.spawn(add, .{ fs, &sum, n }) catch try add(fs, &sum, n); } // 起不了并发的挨个做
        g.wait();
        io.println($"{sum}");
    });
}

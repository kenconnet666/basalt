// 套接字的一头交给子进程，这边关掉自己那份：孩子那头照样通（2027-01-02：阻塞版的 close 一概先 shutdown——叫醒别的线程用的——
// 它动的是套接字本身，孩子那头跟着断；macOS 的调试器起 debugserver 就是这么接的，一个也连不上）
// #not: wasm32, runner, windows
// #test
// #output: ok   这边关掉自己那份，孩子接着用
// #output: 1 passed, 0 failed
import std.core.fmt;
import std.core.mem;
import std.core.testing;
import std.io;
import std.io.process;
import std.sys.posix;

extern fn socketpair(domain: i32, kind: i32, protocol: i32, fds: *[2]i32) i32;

test "这边关掉自己那份，孩子接着用" {
    try through(io.blocking());
    try io.run(|fs| => through(fs));
}

fn through(fs: io.Io) !void {
    const a = testing.allocator();
    var fds: [2]i32 = undefined;
    try #expect(socketpair(1, posix.sock_stream, 0, &fds) == 0);
    const near = io.LocalStream{ .sock = .{ .handle = fds[0] as i64 } };
    const far = io.LocalStream{ .sock = .{ .handle = fds[1] as i64 } };
    posix.set_cloexec(fds[0]);
    const line = fmt.alloc_print(a, $"cat <&{fds[1]} >&{fds[1]}");
    defer mem.free(a, line);
    var child = try process.spawn(fs, process.shell(line));
    far.close(fs);
    try near.write_all(fs, "hi");
    var got: [2]u8 = undefined;
    try near.read_exact(fs, &got);
    try #expect(got[0..] == "hi");
    near.close(fs);
    try #expect(child.wait(fs) == 0);
}

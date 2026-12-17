// #release
// #output: stdin and environment ok
// 用独立进程的 0 号描述符验证短读、二进制字节和 EOF。修改的环境变量只影响这个进程。
import builtin;
import std.io;
import std.core.mem;
import std.sys.posix;

extern fn _pipe(fds: *[2]i32, size: u32, flags: i32) i32;
extern fn _write(fd: i32, bytes: [*]const u8, len: u32) i32;
extern fn _dup2(from: i32, to: i32) i32;
extern fn _close(fd: i32) i32;
extern fn write(fd: i32, bytes: [*]const u8, len: usize) isize;
extern fn dup2(from: i32, to: i32) i32;
extern fn close(fd: i32) i32;

fn close_fd(fd: i32) void {
    if (builtin.os == .windows) _ = _close(fd) else _ = close(fd);
}

fn pipe_input() !void {
    var fds: [2]i32 = undefined;
    const win = builtin.os == .windows;
    const rc = if (win) _pipe(&fds, 4096, 0x8000) else posix.pipe_cloexec(&fds);
    if (rc != 0) return error.pipe_failed;
    if (fds[0] != 0) {
        const copied = if (win) _dup2(fds[0], 0) else dup2(fds[0], 0);
        if (copied < 0) { close_fd(fds[0]); return error.dup_failed; };
        close_fd(fds[0]);
    }
    const data = [_]u8{ 'a', 0, 13, 10, 26, 255 };
    const n = if (win) _write(fds[1], &data, 6) else write(fds[1], &data, 6);
    close_fd(fds[1]);
    if (n != 6) return error.write_failed;
    var buf: [32]u8 = undefined;
    const reader = io.stdin();
    try reader.read_exact(buf[0..2]);
    try #expect((try reader.read(buf[2..])) == 4);
    try #expect(buf[0..6] == data[0..]);
    try #expect((try reader.read(&buf)) == 0);
}

pub fn main() !void {
    try pipe_input();
    const a = mem.c_allocator();
    const name = "BASALT_ENV_ROUNDTRIP";
    try io.process.set_env(name, "A=B");
    var snapshot = try io.process.environ(a);
    io.process.set_env(name, "") catch |err| { snapshot.deinit(a); return err; };
    const empty = (io.process.env_var(a, name) catch |err| { snapshot.deinit(a); return err; });
    if (empty == null) { snapshot.deinit(a); return error.missing_empty; }
    #expect(empty.len == 0) catch |err| { mem.free(a, empty); snapshot.deinit(a); return err; };
    io.process.set_env(name, null) catch |err| { mem.free(a, empty); snapshot.deinit(a); return err; };
    #expect((io.process.env_var(a, name) catch |err| { mem.free(a, empty); snapshot.deinit(a); return err; }) == null) catch |err| { mem.free(a, empty); snapshot.deinit(a); return err; };
    var found = false;
    for s in snapshot.list { if (s == "BASALT_ENV_ROUNDTRIP=A=B") found = true; }
    #expect(found) catch |err| { mem.free(a, empty); snapshot.deinit(a); return err; };

    var long: [320]u8 = undefined;
    mem.set(&long, 'X');
    io.process.set_env(&long, "long") catch |err| { mem.free(a, empty); snapshot.deinit(a); return err; };
    const value = (io.process.env_var(a, &long) catch |err| { io.process.set_env(&long, null) catch {}; mem.free(a, empty); snapshot.deinit(a); return err; });
    if (value == null) { io.process.set_env(&long, null) catch {}; mem.free(a, empty); snapshot.deinit(a); return error.missing_long; }
    const run_main: Fn() !void = || => {
        try #expect(value == "long");
        try #expect_error(error.invalid_argument, io.process.set_env("", "bad"));
        try #expect_error(error.invalid_argument, io.process.set_env("a=b", "bad"));
        try #expect_error(error.invalid_argument, io.process.set_env("a\x00b", "bad"));
        try #expect_error(error.invalid_argument, io.process.set_env(name, "x\x00y"));
        io.println("stdin and environment ok");
    };
    const result = run_main();
    mem.free(a, value);
    io.process.set_env(&long, null) catch {};
    mem.free(a, empty);
    snapshot.deinit(a);
    return result;
}

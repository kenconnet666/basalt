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

fn pipe_input() anyerror!void {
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
    reader.read_exact(buf[0..2]) catch |err| return err;
    #expect((reader.read(buf[2..]) catch |err| return err) == 4) catch |err| return err;
    #expect(buf[0..6] == data[0..]) catch |err| return err;
    #expect((reader.read(&buf) catch |err| return err) == 0) catch |err| return err;
}

pub fn main() anyerror!void {
    pipe_input() catch |err| return err;
    const a = mem.c_allocator();
    const name = "BASALT_ENV_ROUNDTRIP";
    io.process.set_env(name, "A=B") catch |err| return err;
    var snapshot = io.process.environ(a) catch |err| return err;
    io.process.set_env(name, "") catch |err| { snapshot.deinit(a); return err; };
    const empty = (io.process.env_var(a, name) catch |err| { snapshot.deinit(a); return err; }) orelse { snapshot.deinit(a); return error.missing_empty; };
    #expect(empty.len == 0) catch |err| { mem.free(a, empty); snapshot.deinit(a); return err; };
    io.process.set_env(name, null) catch |err| { mem.free(a, empty); snapshot.deinit(a); return err; };
    #expect((io.process.env_var(a, name) catch |err| { mem.free(a, empty); snapshot.deinit(a); return err; }) == null) catch |err| { mem.free(a, empty); snapshot.deinit(a); return err; };
    var found = false;
    for (snapshot.list) |s| if (s == "BASALT_ENV_ROUNDTRIP=A=B") found = true;
    #expect(found) catch |err| { mem.free(a, empty); snapshot.deinit(a); return err; };

    var long: [320]u8 = undefined;
    mem.set(&long, 'X');
    io.process.set_env(&long, "long") catch |err| { mem.free(a, empty); snapshot.deinit(a); return err; };
    const value = (io.process.env_var(a, &long) catch |err| { io.process.set_env(&long, null) catch {}; mem.free(a, empty); snapshot.deinit(a); return err; }) orelse { io.process.set_env(&long, null) catch {}; mem.free(a, empty); snapshot.deinit(a); return error.missing_long; };
    const failed_with: ?anyerror = finish: {
        #expect(value == "long") catch |err| break :finish err;
        #expect_error(error.invalid_argument, io.process.set_env("", "bad")) catch |err| break :finish err;
        #expect_error(error.invalid_argument, io.process.set_env("a=b", "bad")) catch |err| break :finish err;
        #expect_error(error.invalid_argument, io.process.set_env("a\x00b", "bad")) catch |err| break :finish err;
        #expect_error(error.invalid_argument, io.process.set_env(name, "x\x00y")) catch |err| break :finish err;
        io.println("stdin and environment ok");
        break :finish null;
    };
    mem.free(a, value);
    io.process.set_env(&long, null) catch {};
    mem.free(a, empty);
    snapshot.deinit(a);
    if (failed_with) |failure| return failure;
}

// #release
// #output: stdin and environment ok
// 用独立进程的 0 号描述符验证短读、二进制字节和 EOF。修改的环境变量只影响这个进程。
import builtin;
import std.io;
import std.core.mem;
import std.sys.posix;

extern fn CreatePipe(read: *?*anyopaque, write: *?*anyopaque, attrs: ?*anyopaque, size: u32) i32;
extern fn SetStdHandle(which: u32, h: *anyopaque) i32;
extern fn WriteFile(h: *anyopaque, p: [*]const u8, n: u32, written: *u32, overlapped: ?*anyopaque) i32;
extern fn CloseHandle(h: *anyopaque) i32;
extern fn write(fd: i32, bytes: [*]const u8, len: usize) isize;
extern fn dup2(from: i32, to: i32) i32;
extern fn close(fd: i32) i32;

// Windows：标准输入是进程的 STD_INPUT_HANDLE（std 直接读句柄，不经 C 运行时的 0 号描述符）
fn pipe_input_windows() !void {
    var r: ?*anyopaque = null;
    var w: ?*anyopaque = null;
    if (CreatePipe(&r, &w, null, 4096) == 0) return error.pipe_failed;
    if (SetStdHandle(0xfffffff6, r.!) == 0) return error.dup_failed; // STD_INPUT_HANDLE
    const data = [_]u8{ 'a', 0, 13, 10, 26, 255 };
    var n: u32 = 0;
    _ = WriteFile(w.!, &data, 6, &n, null);
    _ = CloseHandle(w.!);
    if (n != 6) return error.write_failed;
    try read_back(&data);
}

fn read_back(data: *const [6]u8) !void {
    var buf: [32]u8 = undefined;
    const reader = io.stdin();
    try reader.read_exact(buf[0..2]);
    try #expect((try reader.read(buf[2..])) == 4);
    try #expect(buf[0..6] == data[0..]);
    try #expect((try reader.read(&buf)) == 0);
}

fn pipe_input() !void {
    if (builtin.os == .windows) return pipe_input_windows();
    var fds: [2]i32 = undefined;
    const rc = posix.pipe_cloexec(&fds);
    if (rc != 0) return error.pipe_failed;
    if (fds[0] != 0) {
        if (dup2(fds[0], 0) < 0) { _ = close(fds[0]); return error.dup_failed; };
        _ = close(fds[0]);
    }
    const data = [_]u8{ 'a', 0, 13, 10, 26, 255 };
    const n = write(fds[1], &data, 6);
    _ = close(fds[1]);
    if (n != 6) return error.write_failed;
    try read_back(&data);
}

pub fn main() !void {
    try pipe_input();
    const a = mem.c_allocator();
    const name = "BASALT_ENV_ROUNDTRIP";
    try io.process.set_env(name, "A=B");
    var snapshot = try io.process.environ(a);
    defer snapshot.deinit(a);
    try io.process.set_env(name, "");
    const empty = (try io.process.env_var(a, name)) ?? return error.missing_empty;
    defer mem.free(a, empty);
    try #expect(empty.len == 0);
    try io.process.set_env(name, null);
    try #expect((try io.process.env_var(a, name)) == null);
    var found = false;
    for s in snapshot.list { if (s == "BASALT_ENV_ROUNDTRIP=A=B") found = true; }
    try #expect(found);

    var long: [320]u8 = undefined;
    mem.set(&long, 'X');
    try io.process.set_env(&long, "long");
    defer io.process.set_env(&long, null) catch {};
    const value = (try io.process.env_var(a, &long)) ?? return error.missing_long;
    defer mem.free(a, value);
    try #expect(value == "long");
    try #expect_error(error.invalid_argument, io.process.set_env("", "bad"));
    try #expect_error(error.invalid_argument, io.process.set_env("a=b", "bad"));
    try #expect_error(error.invalid_argument, io.process.set_env("a\x00b", "bad"));
    try #expect_error(error.invalid_argument, io.process.set_env(name, "x\x00y"));
    io.println("stdin and environment ok");
}
// #not: wasm32（WASI 没有进程、管道；放在最后：上面的行号不变）

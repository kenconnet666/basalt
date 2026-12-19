//! C 的标准输出、标准错误（std.diag.runtime.streams 经 FILE 写，和 C 的缓冲、退出时的刷新共用）：
//! stdout 对着终端按行缓冲、不然攒满再写；stderr 不缓冲（同 glibc）。只有这两个流，fopen 这些不做（std 不用）。

import .sys.{Lock, call, s, get_errno};
import .abi;

pub const File = struct {
    fd: i32,
    mode: u8, // 0 攒满再写、1 按行、2 不缓冲（setvbuf 的 _IOFBF、_IOLBF、_IONBF）
    decided: bool = false, // stdout 的模式第一次写的时候按是不是终端定
    lock: Lock = .{},
    len: usize = 0,
    buf: [4096]u8 = undefined,
};

var out_file: File = .{ .fd = 1, .mode = 0 };
var err_file: File = .{ .fd = 2, .mode = 2, .decided = true };

// std 里声明的是 extern var stdout: *FILE：全局变量的初值还不能是别的变量的地址，第一次用以前（入口里）填上
@export("stdout")
var stdout_ptr: usize = 0;
@export("stderr")
var stderr_ptr: usize = 0;

pub fn init() void {
    stdout_ptr = #int_from_ptr(&out_file);
    stderr_ptr = #int_from_ptr(&err_file);
}

fn is_terminal(fd: i32) bool {
    var termios: [64]u8 = undefined;
    return call(.ioctl, s(fd), abi.tcgets, #int_from_ptr(&termios)) == 0;
}

// 写满为止；写不进去（管道关了）就丢掉
fn write_all(fd: i32, data: [*]const u8, n: usize) bool {
    var at: usize = 0;
    while (at < n) {
        const r = call(.write, s(fd), #int_from_ptr(data + at), n - at);
        if (r < 0) {
            if (get_errno() == 4) continue; // EINTR
            return false;
        }
        at += r as usize;
    }
    return true;
}

fn drain(f: *File) bool {
    const ok = write_all(f.fd, &f.buf, f.len);
    f.len = 0;
    return ok;
}

export fn fwrite(data: [*]const u8, size: usize, count: usize, file: *File) usize {
    const n = #checked_mul(size, count) ?? return 0;
    if (n == 0) return 0;
    file.lock.lock();
    defer file.lock.unlock();
    if (!file.decided) {
        file.decided = true;
        if (is_terminal(file.fd)) file.mode = 1;
    }
    if (file.mode == 2) return if (write_all(file.fd, data, n)) count else 0;
    if (file.len + n > file.buf.len) {
        if (!drain(file)) return 0;
        if (n >= file.buf.len) return if (write_all(file.fd, data, n)) count else 0;
    }
    for i in [0..n) { file.buf[file.len + i] = data[i]; }
    file.len += n;
    if (file.mode == 1) {
        for i in [0..n) {
            if (data[i] == '\n') {
                if (!drain(file)) return 0;
                break;
            }
        }
    }
    return count;
}

fn flush(f: *File) i32 {
    f.lock.lock();
    defer f.lock.unlock();
    return if (drain(f)) 0 else -1;
}

// 写出攒着的（exit、abort 前也调）
pub fn flush_all() i32 {
    const a = flush(&out_file);
    const b = flush(&err_file);
    return if (a == 0 and b == 0) 0 else -1;
}

export fn fflush(file: ?*File) i32 {
    const f = file ?? return flush_all();
    return flush(f);
}

export fn setvbuf(file: *File, buf: ?[*]u8, mode: i32, size: usize) i32 {
    _ = buf;
    _ = size;
    if (mode < 0 or mode > 2) return -1;
    _ = fflush(file);
    file.mode = #trunc(u8, mode as u32);
    file.decided = true;
    return 0;
}

export fn isatty(fd: i32) i32 {
    return if (is_terminal(fd)) 1 else 0;
}

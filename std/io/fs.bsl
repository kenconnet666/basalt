//! Io 接口（std.md 第 3.3 节）和阻塞版的实现：文件、计时、并发的两个原语（spawn 起一个并发单元、futex 等 / 叫醒，
//! io.Group 这些搭在它们上面）。等 IO 的代码显式收一个 Io，同一段代码跑在阻塞版和事件版（evented.bsl）上。
//!
//!     const fs = io.blocking();
//!     const text = try io.read_file(fs, a, "config.jsonc");
//!     defer mem.free(a, text);
//!     try io.write_atomic(fs, a, "out.txt", data);     // 同目录写临时文件再换掉：别人读不到写了一半的
//!
//! 路径一律 UTF-8；Windows 上转成 UTF-16，绝对路径加 \\?\ 前缀（长路径）。大小、偏移都是 u64；读写被信号打断时内部重试。
//! 还没做（std.md 第 3.3 节）：网络、进程、文件监视、文件锁、计时器、select / 取消 / 超时、事件版；Windows 上不成对的 UTF-16 文件名
//! （WTF-8）、符号链接的 .no_follow；write_atomic 在 Windows 上用 MoveFileExW（不是 ReplaceFileW）。

import builtin;
import std.mem;
import std.time;
import std.sync;
import std.thread;
import std.collections;

pub const FsError = error{ not_found, access_denied, already_exists, is_dir, not_dir, no_space, invalid_path, read_failed, write_failed, out_of_memory, canceled };

/// 起不了新的并发单元（线程 / 协程）
pub const SpawnError = error{ system_resources, out_of_memory };

/// 所在的并发单元被取消了（组被取消、超时）：正在等 / 以后要等的操作返回它，try 一路退出去
pub const Canceled = error{canceled};

pub const OpenOptions = struct {
    read: bool = true,
    write: bool = false,
    create: bool = false, // 没有就建
    truncate: bool = false, // 打开时清空
    append: bool = false, // 写都接在末尾
    exclusive: bool = false, // 配 create：已经有了就是 already_exists
};

/// 打开的文件：Windows 的 HANDLE、Linux 的 fd
pub const File = struct {
    handle: i64,

    pub fn read(self: File, io: Io, buf: []u8) FsError!usize {
        return io.read(self, buf);
    }

    pub fn write_all(self: File, io: Io, data: []const u8) FsError!void {
        var done: usize = 0;
        while (done < data.len) done += try io.write(self, data[done..]);
    }

    pub fn close(self: File, io: Io) void {
        io.close(self);
    }
};

pub const Stat = struct {
    size: u64,
    is_dir: bool,
    modified_ns: i64, // Unix 时间（纳秒）
};

pub const DirEntry = struct {
    name: []u8, // 从调用方给的分配器分配
    is_dir: bool,
};

/// IO 的接口。阻塞版 io.blocking()；事件版 io.Evented（一个线程上的事件循环 + 有栈协程）
pub const Io = interface {
    fn open(self: *Self, path: []const u8, opts: OpenOptions) FsError!File;
    fn close(self: *Self, f: File) void;
    /// 读进 buf，返回读了几个（0 是读完了）
    fn read(self: *Self, f: File, buf: []u8) FsError!usize;
    /// 写一些，返回写了几个
    fn write(self: *Self, f: File, data: []const u8) FsError!usize;
    fn read_at(self: *Self, f: File, buf: []u8, offset: u64) FsError!usize;
    fn write_at(self: *Self, f: File, data: []const u8, offset: u64) FsError!usize;
    fn stat(self: *Self, path: []const u8) FsError!Stat;
    /// 删文件或空目录
    fn delete(self: *Self, path: []const u8) FsError!void;
    /// 改名（目标已经有了就换掉）
    fn rename(self: *Self, from: []const u8, to: []const u8) FsError!void;
    fn make_dir(self: *Self, path: []const u8) FsError!void;
    /// 目录里的条目（不含 . 和 ..）；名字从 a 分配，用完 free_dir
    fn read_dir(self: *Self, a: mem.Allocator, path: []const u8) FsError![]DirEntry;
    /// 睡 d（被取消时提前醒、返回 error.canceled）
    fn sleep(self: *Self, d: time.Duration) Canceled!void;
    /// 起一个并发的执行单元跑 start(ctx)（阻塞版一个线程、事件版一个协程）；ctx 归调用方管，start 跑完以前别放。
    /// 返回取消它用的句柄（事件版是协程，它做完以前有效；阻塞版是空：线程里的阻塞调用打不断）。带类型的用 io.Group
    fn spawn(self: *Self, start: *fn (?*anyopaque) void, ctx: ?*anyopaque) SpawnError!?*anyopaque;
    /// 取消 spawn 起的一个单元：它正在等的、以后要等的操作返回 error.canceled（已经做完的照常返回结果）
    fn cancel(self: *Self, unit: *anyopaque) void;
    /// 等 *addr 不是 expect 了或者被叫醒（可能假醒，调用方再查）；阻塞版睡线程、事件版让出协程
    fn futex_wait(self: *Self, addr: *const u32, expect: u32) void;
    /// 叫醒等 addr 的（1 个或者全部）
    fn futex_wake(self: *Self, addr: *const u32, all: bool) void;
    // 网络（net.bsl 的 TcpListener / TcpStream 经它们）
    fn tcp_listen(self: *Self, addr: Address) NetError!Socket;
    fn tcp_accept(self: *Self, l: Socket) NetError!Socket;
    fn tcp_connect(self: *Self, addr: Address) NetError!Socket;
    /// 收进 buf，返回收了几个（0 是对方关了）
    fn sock_recv(self: *Self, s: Socket, buf: []u8) NetError!usize;
    /// 发一些，返回发了几个
    fn sock_send(self: *Self, s: Socket, data: []const u8) NetError!usize;
    fn close_socket(self: *Self, s: Socket) void;
    /// 文件监视（watch.bsl）：打开句柄、读一批原始的变化（0 是系统的缓冲满了）；关用 close
    fn watch_open(self: *Self, path: []const u8) FsError!i64;
    fn watch_read(self: *Self, h: i64, buf: []u8, recursive: bool) FsError!usize;
    fn local_listen(self: *Self, path: []const u8) NetError!Socket;
    fn local_accept(self: *Self, l: Socket) NetError!Socket;
    fn local_connect(self: *Self, path: []const u8) NetError!Socket;
    fn udp_bind(self: *Self, addr: Address) NetError!Socket;
    fn udp_send_to(self: *Self, s: Socket, data: []const u8, to: Address) NetError!usize;
    fn udp_recv_from(self: *Self, s: Socket, buf: []u8) NetError!Datagram;
    /// 在另一个线程上跑 start(ctx)，跑完再回来（事件版让出协程等它、不卡循环；阻塞版就在调用的线程上跑）。平常用 io.run_blocking
    fn call_blocking(self: *Self, start: *fn (?*anyopaque) void, ctx: ?*anyopaque) void;
    /// 起子进程（process.bsl；管道的父进程这头用上面的 read / write / close）
    fn process_spawn(self: *Self, cmd: *const Command) ProcessError!Child;
    /// 等子进程结束、收掉它，返回退出码（不响应取消）
    fn process_wait(self: *Self, c: *Child) u32;
    /// 结束子进程和它起的进程
    fn process_kill(self: *Self, c: *Child) void;
};

// ---------------------------------------------------------------- 在 Io 上的辅助

/// 在另一个线程上跑 f(args…) 拿它的返回值：事件版让出协程等它（调 SQLite 这类阻塞的 C 库、DNS 不卡事件循环），阻塞版就地跑。
/// 参数拷进去；等的时候不响应取消（另一个线程上的函数打不断）
pub fn run_blocking(io: Io, f: $F, args: $A) #return_type(F) {
    var job = Blocked(F, A){ .f = f, .args = args, .result = undefined };
    io.call_blocking(Blocked(F, A).entry, &job);
    return job.result;
}

const Blocked(F: type, A: type) = struct {
    f: F,
    args: A,
    result: #return_type(F),

    fn entry(p: ?*anyopaque) void {
        const self = p.? as *Self;
        if (#return_type(F) == void) {
            #call(self.f, self.args);
        } else {
            self.result = #call(self.f, self.args);
        }
    }
};

/// 整个文件读进来（从 a 分配）
pub fn read_file(io: Io, a: mem.Allocator, path: []const u8) FsError![]u8 {
    const f = try io.open(path, .{});
    defer io.close(f);
    var out: collections.List(u8) = .{};
    errdefer out.deinit(a);
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = try io.read(f, &buf);
        if (n == 0) break;
        out.append_slice(a, buf[0..n]) catch return error.out_of_memory;
    }
    return out.to_owned_slice(a) catch return error.out_of_memory;
}

/// 写整个文件（没有就建、有就清空）
pub fn write_file(io: Io, path: []const u8, data: []const u8) FsError!void {
    const f = try io.open(path, .{ .read = false, .write = true, .create = true, .truncate = true });
    defer io.close(f);
    try f.write_all(io, data);
}

/// 原子地替换：同目录写一个临时文件，再改名换掉（编辑器、热重载读的时候读不到写了一半的）
pub fn write_atomic(io: Io, a: mem.Allocator, path: []const u8, data: []const u8) FsError!void {
    const tmp = mem.alloc(a, u8, path.len + 8) catch return error.out_of_memory;
    defer mem.free(a, tmp);
    mem.copy(tmp[0..path.len], path);
    mem.copy(tmp[path.len..], ".bs-tmp\x00"[0..8]);
    const tmp_path = tmp[0 .. path.len + 7];
    try write_file(io, tmp_path, data);
    io.rename(tmp_path, path) catch |e| {
        io.delete(tmp_path) catch {};
        return e;
    };
}

/// 放掉 read_dir 给的
pub fn free_dir(a: mem.Allocator, entries: []DirEntry) void {
    for (entries) |e| mem.free(a, e.name);
    mem.free(a, entries);
}

// ---------------------------------------------------------------- 阻塞版

pub const Blocking = struct {
    pub fn open(self: *Blocking, path: []const u8, opts: OpenOptions) FsError!File {
        _ = self;
        return open_file(path, opts, false);
    }

    pub fn close(self: *Blocking, f: File) void {
        _ = self;
        if (builtin.os == .windows) {
            _ = CloseHandle(#ptr_from_int(*anyopaque, f.handle as usize));
        } else {
            _ = close(f.handle as i32);
        }
    }

    pub fn read(self: *Blocking, f: File, buf: []u8) FsError!usize {
        _ = self;
        if (builtin.os == .windows) {
            var got: u32 = 0;
            const n = #min(buf.len, 0x40000000) as u32;
            if (ReadFile(#ptr_from_int(*anyopaque, f.handle as usize), buf.ptr, n, &got, null) == 0) {
                if (GetLastError() == 109) return 0; // ERROR_BROKEN_PIPE：管道的另一头关了，算读完
                return error.read_failed;
            }
            return got as usize;
        } else {
            while (true) {
                const n = read(f.handle as i32, buf.ptr, buf.len);
                if (n >= 0) return n as usize;
                if (errno() != 4) return error.read_failed;
            }
        }
    }

    pub fn write(self: *Blocking, f: File, data: []const u8) FsError!usize {
        _ = self;
        if (builtin.os == .windows) {
            var put: u32 = 0;
            const n = #min(data.len, 0x40000000) as u32;
            if (WriteFile(#ptr_from_int(*anyopaque, f.handle as usize), data.ptr, n, &put, null) == 0) return win_write_error();
            return put as usize;
        } else {
            while (true) {
                const n = write(f.handle as i32, data.ptr, data.len);
                if (n >= 0) return n as usize;
                const e = errno();
                if (e == 28) return error.no_space;
                if (e != 4) return error.write_failed;
            }
        }
    }

    pub fn read_at(self: *Blocking, f: File, buf: []u8, offset: u64) FsError!usize {
        _ = self;
        if (builtin.os == .windows) {
            var ov = Overlapped{ .internal = 0, .internal_high = 0, .offset = offset as u32, .offset_high = (offset >> 32) as u32, .event = null };
            var got: u32 = 0;
            const n = #min(buf.len, 0x40000000) as u32;
            if (ReadFile(#ptr_from_int(*anyopaque, f.handle as usize), buf.ptr, n, &got, &ov) == 0) {
                if (GetLastError() == 38) return 0; // ERROR_HANDLE_EOF
                return error.read_failed;
            }
            return got as usize;
        } else {
            while (true) {
                const n = pread64(f.handle as i32, buf.ptr, buf.len, offset as i64);
                if (n >= 0) return n as usize;
                if (errno() != 4) return error.read_failed;
            }
        }
    }

    pub fn write_at(self: *Blocking, f: File, data: []const u8, offset: u64) FsError!usize {
        _ = self;
        if (builtin.os == .windows) {
            var ov = Overlapped{ .internal = 0, .internal_high = 0, .offset = offset as u32, .offset_high = (offset >> 32) as u32, .event = null };
            var put: u32 = 0;
            const n = #min(data.len, 0x40000000) as u32;
            if (WriteFile(#ptr_from_int(*anyopaque, f.handle as usize), data.ptr, n, &put, &ov) == 0) return win_write_error();
            return put as usize;
        } else {
            while (true) {
                const n = pwrite64(f.handle as i32, data.ptr, data.len, offset as i64);
                if (n >= 0) return n as usize;
                const e = errno();
                if (e == 28) return error.no_space;
                if (e != 4) return error.write_failed;
            }
        }
    }

    pub fn stat(self: *Blocking, path: []const u8) FsError!Stat {
        _ = self;
        return stat_path(path);
    }

    pub fn delete(self: *Blocking, path: []const u8) FsError!void {
        _ = self;
        return delete_path(path);
    }

    pub fn rename(self: *Blocking, from: []const u8, to: []const u8) FsError!void {
        _ = self;
        return rename_path(from, to);
    }

    pub fn make_dir(self: *Blocking, path: []const u8) FsError!void {
        _ = self;
        return make_dir_path(path);
    }

    pub fn read_dir(self: *Blocking, a: mem.Allocator, path: []const u8) FsError![]DirEntry {
        _ = self;
        return read_dir_path(a, path);
    }

    pub fn sleep(self: *Blocking, d: time.Duration) Canceled!void {
        _ = self;
        sleep_thread(d);
    }

    /// 一个新线程（跑完自己收拾）；没有取消用的句柄
    pub fn spawn(self: *Blocking, start: *fn (?*anyopaque) void, ctx: ?*anyopaque) SpawnError!?*anyopaque {
        _ = self;
        var t = try thread.spawn(mem.gpa(), .{}, call_start, .{ start, ctx });
        t.detach();
        return null;
    }

    /// 阻塞版不会拿到句柄（spawn 给的是空）
    pub fn cancel(self: *Blocking, unit: *anyopaque) void {
        _ = self;
        _ = unit;
    }

    pub fn futex_wait(self: *Blocking, addr: *const u32, expect: u32) void {
        _ = self;
        _ = sync.futex_wait(addr, expect, null);
    }

    pub fn futex_wake(self: *Blocking, addr: *const u32, all: bool) void {
        _ = self;
        sync.futex_wake(addr, all);
    }

    pub fn tcp_listen(self: *Blocking, addr: Address) NetError!Socket {
        _ = self;
        return tcp_listen_sync(addr);
    }

    pub fn tcp_accept(self: *Blocking, l: Socket) NetError!Socket {
        _ = self;
        return tcp_accept_sync(l);
    }

    pub fn tcp_connect(self: *Blocking, addr: Address) NetError!Socket {
        _ = self;
        return tcp_connect_sync(addr);
    }

    pub fn sock_recv(self: *Blocking, s: Socket, buf: []u8) NetError!usize {
        _ = self;
        return recv_sync(s, buf);
    }

    pub fn sock_send(self: *Blocking, s: Socket, data: []const u8) NetError!usize {
        _ = self;
        return send_sync(s, data);
    }

    pub fn close_socket(self: *Blocking, s: Socket) void {
        _ = self;
        close_sock(s);
    }

    pub fn watch_open(self: *Blocking, path: []const u8) FsError!i64 {
        _ = self;
        return watch_open_path(path, false);
    }

    pub fn watch_read(self: *Blocking, h: i64, buf: []u8, recursive: bool) FsError!usize {
        _ = self;
        return watch_read_sync(h, buf, recursive);
    }

    pub fn local_listen(self: *Blocking, path: []const u8) NetError!Socket {
        _ = self;
        return local_listen_sync(path);
    }

    pub fn local_accept(self: *Blocking, l: Socket) NetError!Socket {
        _ = self;
        return local_accept_sync(l);
    }

    pub fn local_connect(self: *Blocking, path: []const u8) NetError!Socket {
        _ = self;
        return local_connect_sync(path);
    }

    pub fn udp_bind(self: *Blocking, addr: Address) NetError!Socket {
        _ = self;
        return udp_bind_sync(addr);
    }

    pub fn udp_send_to(self: *Blocking, s: Socket, data: []const u8, to: Address) NetError!usize {
        _ = self;
        return send_to_sync(s, data, to);
    }

    pub fn udp_recv_from(self: *Blocking, s: Socket, buf: []u8) NetError!Datagram {
        _ = self;
        return recv_from_sync(s, buf);
    }

    pub fn call_blocking(self: *Blocking, start: *fn (?*anyopaque) void, ctx: ?*anyopaque) void {
        _ = self;
        start(ctx);
    }

    pub fn process_spawn(self: *Blocking, cmd: *const Command) ProcessError!Child {
        _ = self;
        return spawn_child(cmd, false);
    }

    pub fn process_wait(self: *Blocking, c: *Child) u32 {
        _ = self;
        return wait_blocking(c);
    }

    pub fn process_kill(self: *Blocking, c: *Child) void {
        _ = self;
        kill_child(c);
    }
};

fn call_start(start: *fn (?*anyopaque) void, ctx: ?*anyopaque) void {
    start(ctx);
}

/// 让当前线程睡 d（阻塞版的 sleep；事件版在协程外面时也用）
pub fn sleep_thread(d: time.Duration) void {
    if (builtin.os == .windows) {
        Sleep(((d.ns + 999999) / 1000000) as u32);
    } else {
        var ts = Timespec{ .sec = (d.ns / 1000000000) as i64, .nsec = (d.ns % 1000000000) as i64 };
        while (nanosleep(&ts, &ts) != 0) {}
    }
}

var blocking_state: Blocking = .{};

/// 阻塞版的 Io（读写直接阻塞调用的线程）
pub fn blocking() Io {
    return &blocking_state as Io;
}

// ---------------------------------------------------------------- 两个版本共用的同步实现（事件版的元数据操作暂时也在循环的线程上直接做）

/// 打开：overlapped 是 Windows 的 FILE_FLAG_OVERLAPPED（事件版接 IOCP；这样的句柄没有文件位置，读写都要给偏移）
pub fn open_file(path: []const u8, opts: OpenOptions, overlapped: bool) FsError!File {
    if (builtin.os == .windows) {
        var wide: WidePath = undefined;
        const w = try wide_path(path, &wide);
        var access: u32 = 0;
        if (opts.read) access |= 0x80000000; // GENERIC_READ
        if (opts.append) access |= 0x0004 else if (opts.write) access |= 0x40000000; // FILE_APPEND_DATA / GENERIC_WRITE
        var disposition: u32 = 3; // OPEN_EXISTING
        if (opts.create and opts.exclusive) {
            disposition = 1; // CREATE_NEW
        } else if (opts.create and opts.truncate) {
            disposition = 2; // CREATE_ALWAYS
        } else if (opts.create) {
            disposition = 4; // OPEN_ALWAYS
        } else if (opts.truncate) {
            disposition = 5; // TRUNCATE_EXISTING
        }
        var flags: u32 = 0x80 | 0x02000000; // NORMAL | BACKUP_SEMANTICS（目录也能开）
        if (overlapped) flags |= 0x40000000; // FILE_FLAG_OVERLAPPED
        const h = CreateFileW(w, access, 7, null, disposition, flags, null) orelse return win_error(); // 共享读写删
        if (#int_from_ptr(h) == 0xFFFFFFFFFFFFFFFF) return win_error(); // INVALID_HANDLE_VALUE
        return File{ .handle = #int_from_ptr(h) as i64 };
    } else {
        var z: ZPath = undefined;
        const p = try z_path(path, &z);
        var flags: i32 = 0x80000; // O_CLOEXEC
        if (opts.read and (opts.write or opts.append)) flags |= 2 else if (opts.write or opts.append) flags |= 1;
        if (opts.create) flags |= 0x40;
        if (opts.exclusive) flags |= 0x80;
        if (opts.truncate) flags |= 0x200;
        if (opts.append) flags |= 0x400;
        while (true) {
            const fd = open(p, flags, 0o666 as u32);
            if (fd >= 0) return File{ .handle = fd as i64 };
            const e = errno();
            if (e != 4) return posix_error(e); // EINTR：重试
        }
    }
}

pub fn stat_path(path: []const u8) FsError!Stat {
    if (builtin.os == .windows) {
        var wide: WidePath = undefined;
        const w = try wide_path(path, &wide);
        var d: FileAttributeData = undefined;
        if (GetFileAttributesExW(w, 0, &d) == 0) return win_error();
        const ft = ((d.write_high as u64) << 32) | (d.write_low as u64); // 1601 年起的 100 纳秒
        return Stat{ .size = ((d.size_high as u64) << 32) | (d.size_low as u64), .is_dir = d.attributes & 0x10 != 0, .modified_ns = ((ft as i64) - 116444736000000000) * 100 };
    } else {
        var z: ZPath = undefined;
        const p = try z_path(path, &z);
        var st: StatBuf = undefined;
        if (fstatat(-100, p, &st, 0) != 0) return posix_error(errno()); // AT_FDCWD
        return Stat{ .size = st.size as u64, .is_dir = st.mode & 0o170000 == 0o040000, .modified_ns = st.mtime_sec * 1000000000 + st.mtime_nsec };
    }
}

pub fn delete_path(path: []const u8) FsError!void {
    if (builtin.os == .windows) {
        var wide: WidePath = undefined;
        const w = try wide_path(path, &wide);
        if (DeleteFileW(w) != 0) return;
        const e = GetLastError();
        if (e == 5 and RemoveDirectoryW(w) != 0) return; // 目录：DeleteFileW 给 ACCESS_DENIED
        return win_error_code(e);
    } else {
        var z: ZPath = undefined;
        const p = try z_path(path, &z);
        if (unlink(p) == 0) return;
        const e = errno();
        if (e == 21 and rmdir(p) == 0) return; // EISDIR：是目录
        return posix_error(e);
    }
}

pub fn rename_path(from: []const u8, to: []const u8) FsError!void {
    if (builtin.os == .windows) {
        var wf: WidePath = undefined;
        var wt: WidePath = undefined;
        const a = try wide_path(from, &wf);
        const b = try wide_path(to, &wt);
        if (MoveFileExW(a, b, 1 | 8) == 0) return win_error(); // REPLACE_EXISTING | WRITE_THROUGH
    } else {
        var zf: ZPath = undefined;
        var zt: ZPath = undefined;
        const a = try z_path(from, &zf);
        const b = try z_path(to, &zt);
        if (rename(a, b) != 0) return posix_error(errno());
    }
}

pub fn make_dir_path(path: []const u8) FsError!void {
    if (builtin.os == .windows) {
        var wide: WidePath = undefined;
        const w = try wide_path(path, &wide);
        if (CreateDirectoryW(w, null) == 0) return win_error();
    } else {
        var z: ZPath = undefined;
        const p = try z_path(path, &z);
        if (mkdir(p, 0o777) != 0) return posix_error(errno());
    }
}

/// 文件监视（watch.bsl）的句柄：Windows 是目录（overlapped：事件版接完成端口），Linux 是 inotify 的 fd
pub fn watch_open_path(path: []const u8, overlapped: bool) FsError!i64 {
    if (builtin.os == .windows) {
        var wide: WidePath = undefined;
        const w = try wide_path(path, &wide);
        var flags: u32 = 0x02000000; // FILE_FLAG_BACKUP_SEMANTICS：打开目录
        if (overlapped) flags |= 0x40000000;
        const h = CreateFileW(w, 1, 7, null, 3, flags, null) orelse return win_error(); // FILE_LIST_DIRECTORY，共享读写删，OPEN_EXISTING
        if (#int_from_ptr(h) == 0xFFFFFFFFFFFFFFFF) return win_error();
        return #int_from_ptr(h) as i64;
    } else {
        const fd = inotify_init1(0x80000); // IN_CLOEXEC
        if (fd < 0) return posix_error(errno());
        return fd as i64;
    }
}

/// Linux：给 inotify 加一个目录的监视（新建、删除、改名、修改、目录自己被删），返回监视号
pub fn watch_add_path(fd: i64, path: []const u8) FsError!i32 {
    if (builtin.os == .windows) {
        return error.invalid_path;
    } else {
        var z: ZPath = undefined;
        const p = try z_path(path, &z);
        const wd = inotify_add_watch(fd as i32, p, 0x2 | 0x40 | 0x80 | 0x100 | 0x200 | 0x400 | 0x01000000); // … | IN_ONLYDIR
        if (wd < 0) return posix_error(errno());
        return wd;
    }
}

/// 阻塞地读一批原始的变化；0：系统的缓冲满了（Windows）
pub fn watch_read_sync(h: i64, buf: []u8, recursive: bool) FsError!usize {
    if (builtin.os == .windows) {
        var got: u32 = 0;
        if (ReadDirectoryChangesW(#ptr_from_int(*anyopaque, h as usize), buf.ptr, #min(buf.len, 0x10000) as u32, if (recursive) 1 else 0, watch_filter, &got, null, null) == 0) return win_error();
        return got as usize;
    } else {
        while (true) {
            const n = read(h as i32, buf.ptr, buf.len);
            if (n >= 0) return n as usize;
            if (errno() != 4) return error.read_failed;
        }
    }
}

/// Windows 要收的变化：文件名、目录名、大小、最后写的时间、新建
pub const watch_filter: u32 = 0x1 | 0x2 | 0x8 | 0x10 | 0x40;

pub fn read_dir_path(a: mem.Allocator, path: []const u8) FsError![]DirEntry {
    var out: collections.List(DirEntry) = .{};
    errdefer {
        for (out.items) |e| mem.free(a, e.name);
        out.deinit(a);
    }
    if (builtin.os == .windows) {
        var pat: [4096]u8 = undefined; // path\*
        if (path.len + 2 > pat.len) return error.invalid_path;
        mem.copy(pat[0..path.len], path);
        pat[path.len] = '\\';
        pat[path.len + 1] = '*';
        var wide: WidePath = undefined;
        const w = try wide_path(pat[0 .. path.len + 2], &wide);
        var fd: FindData = undefined;
        const h = FindFirstFileW(w, &fd) orelse return win_error();
        if (#int_from_ptr(h) == 0xFFFFFFFFFFFFFFFF) return win_error();
        defer _ = FindClose(h);
        while (true) {
            var name: [1040]u8 = undefined;
            const n = WideCharToMultiByte(65001, 0, &fd.name, -1, &name, 1040, null, null);
            if (n > 1) {
                const s = name[0 .. (n - 1) as usize];
                if (!mem.eql(s, ".") and !mem.eql(s, "..")) {
                    const copy = mem.dupe(a, u8, s) catch return error.out_of_memory;
                    out.push(a, .{ .name = copy, .is_dir = fd.attributes & 0x10 != 0 }) catch {
                        mem.free(a, copy);
                        return error.out_of_memory;
                    };
                }
            }
            if (FindNextFileW(h, &fd) == 0) break;
        }
    } else {
        var z: ZPath = undefined;
        const p = try z_path(path, &z);
        const d = opendir(p) orelse return posix_error(errno());
        defer _ = closedir(d);
        while (readdir(d)) |e| {
            var n: usize = 0;
            while (e.name[n] != 0) n += 1;
            const s = e.name[0..n];
            if (mem.eql(s, ".") or mem.eql(s, "..")) continue;
            const copy = mem.dupe(a, u8, s) catch return error.out_of_memory;
            out.push(a, .{ .name = copy, .is_dir = e.kind == 4 }) catch { // DT_DIR
                mem.free(a, copy);
                return error.out_of_memory;
            };
        }
    }
    return out.to_owned_slice(a) catch return error.out_of_memory;
}

// ---------------------------------------------------------------- 路径和错误

const WidePath = [4096]u16;
const ZPath = [4096]u8;

// UTF-8 → 以 0 结尾的 UTF-16（Windows）；绝对路径（C:\…、\\server\…）加 \\?\，斜杠换成反斜杠（\\?\ 下不认 /）
fn wide_path(path: []const u8, buf: *WidePath) FsError![*]const u16 {
    var start: usize = 0;
    const absolute = (path.len >= 3 and path[1] == ':' and (path[2] == '\\' or path[2] == '/'));
    if (absolute) {
        buf[0] = '\\';
        buf[1] = '\\';
        buf[2] = '?';
        buf[3] = '\\';
        start = 4;
    }
    if (path.len == 0) return error.invalid_path;
    const n = MultiByteToWideChar(65001, 8, path.ptr, path.len as i32, buf[start..].ptr, (buf.len - start - 1) as i32); // MB_ERR_INVALID_CHARS
    if (n <= 0) return error.invalid_path;
    const end = start + (n as usize);
    if (absolute) {
        // 路径很短：不向量化、不展开（向量化以后再过一遍 O2 还能省一截，白白长代码）
        @vectorize(false) @unroll(1) for (buf[start..end]) |*c| {
            if (c.* == '/') c.* = '\\';
        }
    }
    buf[end] = 0;
    return buf[0..].ptr;
}

// 以 0 结尾的副本（Linux 的系统调用要）
fn z_path(path: []const u8, buf: *ZPath) FsError![*:0]const u8 {
    if (path.len == 0 or path.len >= buf.len) return error.invalid_path;
    mem.copy(buf[0..path.len], path);
    buf[path.len] = 0;
    for (path) |c| if (c == 0) return error.invalid_path;
    return buf[0..].ptr as [*:0]const u8;
}

fn win_error() FsError {
    return win_error_code(GetLastError());
}

fn win_error_code(e: u32) FsError {
    if (e == 2 or e == 3) return error.not_found; // FILE_NOT_FOUND / PATH_NOT_FOUND
    if (e == 5 or e == 32) return error.access_denied; // ACCESS_DENIED / SHARING_VIOLATION
    if (e == 80 or e == 183) return error.already_exists; // FILE_EXISTS / ALREADY_EXISTS
    if (e == 112) return error.no_space; // DISK_FULL
    if (e == 123 or e == 161) return error.invalid_path; // INVALID_NAME / BAD_PATHNAME
    if (e == 267) return error.not_dir; // DIRECTORY
    if (e == 145) return error.access_denied; // DIR_NOT_EMPTY
    return error.read_failed;
}

fn win_write_error() FsError {
    const e = GetLastError();
    if (e == 112) return error.no_space;
    return error.write_failed;
}

pub fn errno() i32 {
    if (builtin.os == .windows) {
        return 0; // 只在 Linux 的分支里用
    } else {
        return __errno_location().*;
    }
}

fn posix_error(e: i32) FsError {
    if (e == 2) return error.not_found; // ENOENT
    if (e == 1 or e == 13 or e == 39) return error.access_denied; // EPERM / EACCES / ENOTEMPTY
    if (e == 17) return error.already_exists; // EEXIST
    if (e == 21) return error.is_dir; // EISDIR
    if (e == 20) return error.not_dir; // ENOTDIR
    if (e == 28) return error.no_space; // ENOSPC
    if (e == 36 or e == 22) return error.invalid_path; // ENAMETOOLONG / EINVAL
    return error.read_failed;
}

// Windows
const Overlapped = struct { internal: u64, internal_high: u64, offset: u32, offset_high: u32, event: ?*anyopaque };
const FileAttributeData = struct {
    attributes: u32,
    create_low: u32,
    create_high: u32,
    access_low: u32,
    access_high: u32,
    write_low: u32,
    write_high: u32,
    size_high: u32,
    size_low: u32,
};
const FindData = struct { // WIN32_FIND_DATAW
    attributes: u32,
    create_low: u32,
    create_high: u32,
    access_low: u32,
    access_high: u32,
    write_low: u32,
    write_high: u32,
    size_high: u32,
    size_low: u32,
    reserved0: u32,
    reserved1: u32,
    name: [260]u16,
    alt_name: [14]u16,
};
extern fn CreateFileW(name: [*]const u16, access: u32, share: u32, sa: ?*anyopaque, disposition: u32, flags: u32, template: ?*anyopaque) ?*anyopaque;
extern fn CloseHandle(h: ?*anyopaque) i32;
extern fn ReadFile(h: ?*anyopaque, buf: [*]u8, n: u32, got: *u32, ov: ?*Overlapped) i32;
extern fn WriteFile(h: ?*anyopaque, data: [*]const u8, n: u32, put: *u32, ov: ?*Overlapped) i32;
extern fn GetLastError() u32;
extern fn GetFileAttributesExW(name: [*]const u16, level: i32, out: *FileAttributeData) i32;
extern fn DeleteFileW(name: [*]const u16) i32;
extern fn RemoveDirectoryW(name: [*]const u16) i32;
extern fn MoveFileExW(from: [*]const u16, to: [*]const u16, flags: u32) i32;
extern fn CreateDirectoryW(name: [*]const u16, sa: ?*anyopaque) i32;
extern fn FindFirstFileW(pattern: [*]const u16, out: *FindData) ?*anyopaque;
extern fn FindNextFileW(h: ?*anyopaque, out: *FindData) i32;
extern fn FindClose(h: ?*anyopaque) i32;
extern fn MultiByteToWideChar(cp: u32, flags: u32, src: [*]const u8, n: i32, dst: [*]u16, cap: i32) i32;
extern fn WideCharToMultiByte(cp: u32, flags: u32, src: [*]const u16, n: i32, dst: [*]u8, cap: i32, def: ?*anyopaque, used: ?*i32) i32;
extern fn Sleep(ms: u32) void;
extern fn ReadDirectoryChangesW(h: ?*anyopaque, buf: [*]u8, len: u32, subtree: i32, filter: u32, got: *u32, ov: ?*Overlapped, routine: ?*anyopaque) i32;

// Linux（glibc，x86_64）
const Timespec = struct { sec: i64, nsec: i64 };
const StatBuf = struct { // struct stat
    dev: u64,
    ino: u64,
    nlink: u64,
    mode: u32,
    uid: u32,
    gid: u32,
    pad0: u32,
    rdev: u64,
    size: i64,
    blksize: i64,
    blocks: i64,
    atime_sec: i64,
    atime_nsec: i64,
    mtime_sec: i64,
    mtime_nsec: i64,
    ctime_sec: i64,
    ctime_nsec: i64,
    reserved: [3]i64,
};
const Dirent = struct { ino: u64, off: i64, reclen: u16, kind: u8, name: [256]u8 }; // struct dirent（= dirent64）
const Dir = struct {};
extern fn open(path: [*:0]const u8, flags: i32, ...) i32;
extern fn close(fd: i32) i32;
extern fn read(fd: i32, buf: [*]u8, n: usize) isize;
extern fn write(fd: i32, data: [*]const u8, n: usize) isize;
extern fn pread64(fd: i32, buf: [*]u8, n: usize, off: i64) isize;
extern fn pwrite64(fd: i32, data: [*]const u8, n: usize, off: i64) isize;
extern fn fstatat(dirfd: i32, path: [*:0]const u8, out: *StatBuf, flags: i32) i32;
extern fn unlink(path: [*:0]const u8) i32;
extern fn rmdir(path: [*:0]const u8) i32;
extern fn rename(from: [*:0]const u8, to: [*:0]const u8) i32;
extern fn mkdir(path: [*:0]const u8, mode: u32) i32;
extern fn opendir(path: [*:0]const u8) ?*Dir;
extern fn readdir(d: *Dir) ?*Dirent;
extern fn closedir(d: *Dir) i32;
extern fn nanosleep(req: *const Timespec, rem: ?*Timespec) i32;
extern fn __errno_location() *i32;
extern fn inotify_init1(flags: i32) i32;
extern fn inotify_add_watch(fd: i32, path: [*:0]const u8, mask: u32) i32;

//*
Io 接口（std.md 第 3.3 节）和阻塞版的实现：文件、计时、并发的两个原语（spawn 起一个并发单元、futex 等 / 叫醒，
io.Group 这些搭在它们上面）。等 IO 的代码显式收一个 Io，同一段代码跑在阻塞版和事件版（evented.bsl）上。

    const fs = io.blocking();
    const text = io.read_file(fs, a, "config.jsonc") catch |err| return err;
    const result = io.write_atomic(fs, a, "out.txt", text);
    mem.free(a, text);
    return result;

路径一律 UTF-8；Windows 上转成 UTF-16，绝对路径加 \\?\ 前缀（长路径）。大小、偏移都是 u64；读写被信号打断时内部重试。
还没做（std.md 第 3.3 节）：Windows 上不成对的 UTF-16 文件名
（WTF-8）、符号链接的 .no_follow；write_atomic 在 Windows 上用 MoveFileExW（不是 ReplaceFileW）。
*//

import builtin;
import std.core.mem;
import std.core.fmt;
import std.core.io.{Buffered, Writer};
import ..index.{stdin};
import std.core.text.glob as matches;
import std.heap;
import std.core.time;
import std.thread.sync;
import std.thread;
import std.core.collections;
import std.sys.posix;
import std.sys;
import ..path.{parent};
import ..process;
import ..process.{Child, Command};
import ..net.{Address, Datagram, Socket};
import ..net.{
    close_sock, local_accept_sync, local_connect_sync, local_listen_sync, recv_from_sync, recv_from_within_sync,
    recv_sync, recv_within_sync,
    send_sync, send_to_sync, tcp_accept_sync, tcp_connect_sync, connect_within_sync, send_within_sync, tcp_listen_sync,
    udp_bind_sync
};
import ..net.sock.{sock_abort};
import ..process.{kill_child, spawn_child, wait_blocking};

// 起不了新的并发单元（线程 / 协程）

// 所在的并发单元被取消了（组被取消、超时）：正在等 / 以后要等的操作返回它，try 一路退出去

pub const OpenOptions = struct {
    read: bool = true,
    write: bool = false,
    create: bool = false, // 没有就建
    truncate: bool = false, // 打开时清空
    append: bool = false, // 写都接在末尾
    exclusive: bool = false, // 配 create：已经有了就是 already_exists
    executable: bool = false, // 配 create：新建的文件能执行（POSIX 的 0o777，照旧减掉 umask；Windows 上不管）
    // 只按位置读写（read_at、write_at：数据库、索引、几个线程各下一块）：没有“当前位置”，顺序的 read / write 是 error.unsupported。
    // Windows 上不写它的话，一次 read_at 要四个系统调用、几个线程的还得一个个排队；写了就是一个、真的同时。别的系统上快慢一样
    positional: bool = false
};

pub const LockKind = enum { shared, exclusive };

// 加文件锁（系统的）；wait 是 false 时别人占着马上给 false，这里锁不了的（没有这种锁的文件系统、句柄不对）是错误
pub fn lock_os(f: File, kind: LockKind, wait: bool) !bool {
    return os_lock_os(f, kind, wait);
}

// 打开的文件：Windows 的 HANDLE、Linux 的 fd
pub const File = struct {
    handle: i64,
    positional: bool = false, // 打开时的 OpenOptions.positional

    /// 同 io.open(path, opts)
    pub fn open(io: Io, path: []const u8, opts: OpenOptions = .{}) !File {
        return io.open(path, opts);
    }

    /// 写一段带插值的文字：try f.print(io, $"{n} done\n");（一次的缓冲在栈上，写完就出去）
    @also_called("println", "printf")
    pub fn print(self: File, io: Io, s: fmt.Interp) !void {
        var buf: [1024]u8 = undefined;
        var out = self.writer(io, &buf);
        try #write(&out, s);
        return out.flush();
    }

    /// 一段段地写：var out = f.writer(io, &buf); try out.print($"…"); … try out.flush();（buf 空着就不缓冲）。
    /// 交给收 io.Writer 的函数写 &out as io.Writer
    @also_called("buffered_writer", "buf_writer")
    pub fn writer(self: File, io: Io, buf: []u8 = &.{}) FileWriter {
        return .{ .file = self, .io, .buf };
    }

    /// 按行、按字节、读满多少地读：var in = f.reader(io, &buf); while (try in.read_line(&line)) |l| { … }
    /// 交给收 io.Reader 的函数写 in.reader()
    @also_called("buffered", "buffered_reader", "stream", "lines", "read_line", "read_lines")
    pub fn reader(self: File, io: Io, buf: []u8) FileReader {
        return .init(.{ .file = self, .io }, buf);
    }

    pub fn read(self: File, io: Io, buf: []u8) !usize {
        return io.read(self, buf);
    }

    /// 从现在的位置起读满 buf；没读满就到头了是 error.end_of_stream
    @also_called("read_full", "read_exactly", "read_n", "read_into")
    pub fn read_exact(self: File, io: Io, buf: []u8) !void {
        var got: usize = 0;
        while (got < buf.len) {
            const n = try io.read(self, buf[got..]);
            if (n == 0) return error.end_of_stream;
            got += n;
        }
    }

    @also_called("write")
    pub fn write_all(self: File, io: Io, data: []const u8) !void {
        var done: usize = 0;
        while (done < data.len) done += (try io.write(self, data[done..]));
    }

    /// 从现在的位置读到末尾（刚打开的就是整个文件），从 a 分配：const text = try f.read_all(io, a); defer mem.free(a, text);
    @also_called("read_to_end", "read_to_end_alloc", "read_to_string", "readall", "slurp")
    pub fn read_all(self: File, io: Io, a: mem.Allocator) ![]u8 {
        var out = collections.List(u8).init(a);
        errdefer out.deinit();
        const long = io.file_len(self) catch 0; // 管道、/proc 底下的没有长度：下面一段段接
        if (long > 0 and long < 1 << 40) {
            const whole = try mem.try_alloc(a, u8, long as usize);
            var done: usize = 0;
            while (done < whole.len) {
                const n = io.read(self, whole[done..]) catch |e| { mem.free(a, whole); return e; };
                if (n == 0) return mem.realloc(a, whole, done); // 已经读过一截的、正被截短的
                done += n;
            }
            out.items = whole; // 正好这么长；还在变长的接着读
            out.cap = whole.len;
        }
        var buf: [65536]u8 = undefined;
        while (true) {
            const n = try io.read(self, &buf);
            if (n == 0) return out.to_owned_slice();
            out.append_slice(buf[0..n]);
        }
    }

    /// 整个文件映射进来只读（MappedFile）；映射好了这个 File 就能关
    @also_called("mmap", "memory_map")
    pub fn map(self: File, io: Io) !MappedFile {
        const n = try io.file_len(self);
        if (n == 0) return .{ .bytes = "" };
        if (n > (1 << 62) or n as usize as u64 != n) return error.out_of_memory; // 32 位的地址放不下
        if (os_map_file(self, n as usize)) |p| return .{ .bytes = p[0 .. n as usize], .mapped = true } else |_| {}
        return .{ .bytes = try self.read_all(io, mem.c_allocator()) }; // 模拟的 Io、网页里：没有映射，读进来
    }

    /// 从 offset 起读进 buf，返回读了几个（到末尾了是 0）；不动顺序读写的位置，几个线程能同时读一个文件的各处
    /// （Windows 上读的那一会儿会挪它：别的线程正顺序读写同一个 File 的，各开各的；每次还要多问、多放回一回位置——
    /// 只按位置读写的，打开时写 .positional = true 就省掉）
    @also_called("pread", "read_from", "seek_read", "seek", "seek_to", "lseek", "fseek", "set_pos", "set_position")
    pub fn read_at(self: File, io: Io, buf: []u8, offset: u64) !usize {
        return io.read_at(self, buf, offset);
    }

    /// 从 offset 起读满 buf；还没读满文件就完了是 error.end_of_stream：定长的记录、文件头用它
    @also_called("read_all_at", "read_full_at", "pread_all", "read_exactly_at")
    pub fn read_exact_at(self: File, io: Io, buf: []u8, offset: u64) !void {
        var done: usize = 0;
        while (done < buf.len) {
            const n = try io.read_at(self, buf[done..], offset + done);
            if (n == 0) return error.end_of_stream;
            done += n;
        }
    }

    /// 从 offset 起读到末尾，从 a 分配；不动顺序读写的位置：跟着日志往下读（上回读到的长度当 offset）
    @also_called("read_rest", "read_tail", "read_to_end_at", "read_from_offset")
    pub fn read_all_from(self: File, io: Io, a: mem.Allocator, offset: u64) ![]u8 {
        var out = collections.List(u8).init(a);
        errdefer out.deinit();
        var buf: [65536]u8 = undefined;
        while (true) {
            const n = try io.read_at(self, &buf, offset + out.items.len);
            if (n == 0) return out.to_owned_slice();
            out.append_slice(buf[0..n]);
        }
    }

    /// 写在 offset 处，写完为止；不动顺序读写的位置
    @also_called("pwrite", "write_all_at", "seek_write")
    pub fn write_at(self: File, io: Io, data: []const u8, offset: u64) !void {
        var done: usize = 0;
        while (done < data.len) done += (try io.write_at(self, data[done..], offset + done));
    }

    /// 现在多长（字节）
    @also_called("size", "length", "get_end_pos", "metadata", "stat")
    pub fn len(self: File, io: Io) !u64 {
        return io.file_len(self);
    }

    /// 改成 n 字节长：短了截掉，长了后面补 0
    @also_called("truncate", "set_end_pos", "resize", "set_size")
    pub fn set_len(self: File, io: Io, n: u64) !void {
        return io.set_file_len(self, n);
    }

    /// 写过的都落到盘上才返回（断电也在；fsync、FlushFileBuffers）。write 只交给了系统，日志、数据库这样的要它。很慢：攒一批调一次
    @also_called("fsync", "flush", "sync_all", "sync_data", "datasync")
    pub fn sync(self: File, io: Io) !void {
        return io.sync_file(self);
    }

    // 整个文件的建议锁（advisory：别的也调 lock 的才挡得住）：exclusive 只有一个，shared 能有几个。等的时候
    // 事件版不占循环、也不占常驻线程，能取消。Windows 是 LockFileEx（按句柄），Linux 是 flock（按打开的那一份；同一个进程里两次 open 也互斥）
    pub fn lock(self: File, io: Io, kind: LockKind) !void {
        _ = try io.lock_file(self, kind, true);
    }

    // 不等：拿不到给 false
    pub fn try_lock(self: File, io: Io, kind: LockKind) bool {
        return io.lock_file(self, kind, false) catch false;
    }

    pub fn unlock(self: File, io: Io) void {
        io.unlock_file(self);
    }

    @releases
    pub fn close(self: File, io: Io) void {
        io.close(self);
    }
};

/// 从文件里读、带缓冲（File.reader 给的）
pub const FileReader = Buffered(FileSource);

const FileSource = struct {
    file: ?File, // 没有的是标准输入（open_input）
    io: Io,

    pub fn read(self: *FileSource, buf: []u8) !usize {
        const f = self.file ?? return stdin().read(buf);
        return f.read(self.io, buf);
    }
};

/// 命令行工具的输入：给了名字是那个文件，没给、或者写的是 "-" 是标准输入（同 cat、grep）
///     var src = try io.open_input(fs, o.file);
///     defer src.close();
///     var in = src.reader(&buf); // 同 File.reader：while (try in.take_line()) |line| { … }
@also_called("file_or_stdin", "open_or_stdin", "fileinput", "FileOrStdin")
pub fn open_input(io: Io, path: ?[]const u8) !Input {
    const p = path ?? return .{ .file = null, .io };
    return .{ .file = if (p == "-") null else try io.open(p), .io };
}

/// open_input 给的：一个文件，或者标准输入
pub const Input = struct {
    file: ?File,
    io: Io,

    @releases
    pub fn close(self: *Input) void {
        if (self.file) |f| f.close(self.io);
        self.file = null;
    }

    /// 读一截，不经缓冲：读了几个字节，0 是到头了
    pub fn read(self: *Input, buf: []u8) !usize {
        const f = self.file ?? return stdin().read(buf);
        return f.read(self.io, buf);
    }

    pub fn reader(self: *const Input, buf: []u8) FileReader {
        return .init(.{ .file = self.file, .io = self.io }, buf);
    }
};

/// 往文件里写的 Writer（File.writer 给的）：缓冲满了、flush 时写出去
pub const FileWriter = struct {
    file: File,
    io: Io,
    buf: []u8,
    len: usize = 0,

    pub fn write(self: *FileWriter, bytes: []const u8) !void {
        if (self.len + bytes.len > self.buf.len) try self.flush();
        if (bytes.len >= self.buf.len) return self.file.write_all(self.io, bytes);
        mem.copy(self.buf[self.len..], bytes);
        self.len += bytes.len;
    }

    pub fn flush(self: *FileWriter) !void {
        const n = self.len;
        self.len = 0;
        if (n > 0) try self.file.write_all(self.io, self.buf[0..n]);
    }

    pub fn writer(self: *FileWriter) Writer {
        return self as Writer;
    }

    pub fn print(self: *FileWriter, s: fmt.Interp) !void {
        return #write(self, s);
    }
};

pub const Stat = struct {
    size: u64,
    is_dir: bool,
    modified_ns: i64, // Unix 时间（纳秒）

    /// 改的时候，本机的时间（夏令时照那一天的），带小数秒，能直接比先后：$"{st.modified()}"
    @also_called("mtime", "modified_time", "last_modified", "last_write_time")
    pub fn modified(self: Stat) time.DateTime {
        const second = 1_000_000_000;
        return time.DateTime.from_unix_local(self.modified_ns.div_floor(second))
            .with_nanos(self.modified_ns.wrap(second) as u32);
    }
};

pub const DirEntry = struct {
    name: []u8, // 从调用方给的分配器分配
    is_dir: bool,
    stat: ?Stat = null, // 列目录时系统顺便给的（Windows）；别处是 null，要就自己 io.stat
};

//*
IO 的接口。阻塞版 io.blocking()；事件版 io.Evented（一个线程上的事件循环，跑有栈协程）。
要等的操作只有一个入口 submit（见 Op）：下面 read、sleep 这些写法都经它。
*//
@instead(
    "append", "append_file", "open_append", "append_to",
    "fs.open(path, .{ .append = true, .create = true }), then f.write_all(fs, data)"
)
pub const Io = interface {
    // 打开一个文件，不写 opts 是只读
    fn open(self: *Self, path: []const u8, opts: OpenOptions = .{}) !File;
    fn close(self: *Self, f: File) void;
    // 交给它一个要等的操作、等它做完（结果在 op.res 里）：事件版在协程里让出、别处阻塞地做
    fn submit(self: *Self, op: *Op) void;
    // 起一个并发的执行单元跑 start(ctx)（阻塞版一个线程、事件版一个有栈协程）；ctx 归调用方管，start 跑完以前别放。
    // 返回取消它用的句柄（事件版有，它做完以前有效；阻塞版是空：线程里的阻塞调用打不断）。带类型的用 io.Group
    fn spawn(self: *Self, start: *fn (?*anyopaque) void, ctx: ?*anyopaque) !?*anyopaque;
    // 取消 spawn 起的一个单元：它正在等的、以后要等的操作返回 error.canceled（已经做完的照常返回结果）
    fn cancel(self: *Self, unit: *anyopaque) void;
    // 叫醒等 addr 的（1 个或者全部）
    fn futex_wake(self: *Self, addr: *const u32, all: bool) void;
    // 不用等的网络、监视、进程的操作（net.bsl、watch.bsl、process.bsl 经它们）
    fn tcp_listen(self: *Self, addr: Address) !Socket;
    fn local_listen(self: *Self, path: []const u8) !Socket;
    fn udp_bind(self: *Self, addr: Address) !Socket;
    // 几个程序共用一个端口；模拟的网上没有这回事，就是平常的绑
    fn udp_bind_shared(self: *Self, addr: Address) !Socket { return self.udp_bind(addr); }
    fn close_socket(self: *Self, s: Socket) void;
    // 文件监视（watch.bsl）的句柄；关用 close
    fn watch_open(self: *Self, path: []const u8) !i64;
    // 起子进程（process.bsl；管道的父进程这头用 read / write / close）
    fn process_spawn(self: *Self, cmd: *const Command) !Child;
    // 结束子进程和它起的进程
    fn process_kill(self: *Self, c: *Child) void;

    // ---- 要等的操作（经 submit：事件版在协程里让出、阻塞版阻塞）

    // 交一个操作、等它做完，给出结果
    pub fn perform(self: *Self, req: Req) Res {
        var op = Op{ .req };
        self.submit(&op);
        return op.res;
    }

    // 读进 buf，返回读了几个（0 是读完了）
    pub fn read(self: *Self, f: File, buf: []u8) !usize {
        if (f.positional) return error.unsupported;
        return self.perform(.{ .read = .{ .f, .buf, .offset = no_offset } }).n;
    }

    // 写一些，返回写了几个
    pub fn write(self: *Self, f: File, data: []const u8) !usize {
        if (f.positional) return error.unsupported;
        return self.perform(.{ .write = .{ .f, .data, .offset = no_offset } }).n;
    }

    pub fn read_at(self: *Self, f: File, buf: []u8, offset: u64) !usize {
        return self.perform(.{ .read = .{ .f, .buf, .offset } }).n;
    }

    pub fn write_at(self: *Self, f: File, data: []const u8, offset: u64) !usize {
        return self.perform(.{ .write = .{ .f, .data, .offset } }).n;
    }

    // ---- 没有异步的系统接口的几样：接口的方法，默认事件版交给常驻线程（run_blocking）、阻塞版就地做；
    // io.SimIo 换成内存里的文件系统（所以要经接口，不直接调系统）

    @also_called("metadata", "file_info", "lstat")
    fn stat(self: *Self, path: []const u8) !Stat {
        return run_blocking(self as Io, stat_path, .{path});
    }

    // 删文件或空目录（目录不空是 not_empty）
    @also_called("unlink", "remove", "remove_file", "delete_file", "rmdir", "remove_dir")
    fn delete(self: *Self, path: []const u8) !void {
        return run_blocking(self as Io, delete_path, .{path});
    }

    /// 修改时间改成现在（不改内容；按用到的先后清缓存的那类用）；给了 at（Unix 时间，纳秒，同 Stat.modified_ns）改成那一刻：
    /// 恢复备份、同步文件夹时照原来的。Windows 记到一百纳秒
    @also_called(
        "utime", "utimes", "set_modified", "set_mtime", "chtimes", "set_times", "set_file_time", "set_last_write_time"
    )
    fn touch(self: *Self, path: []const u8, at: ?i64 = null) !void {
        return run_blocking(self as Io, touch_path, .{ path, at });
    }

    // 改名（目标已经有了就换掉）
    @also_called("move", "replace")
    fn rename(self: *Self, from: []const u8, to: []const u8) !void {
        return run_blocking(self as Io, rename_path, .{ from, to });
    }

    @also_called("mkdir", "create_dir")
    fn make_dir(self: *Self, path: []const u8) !void {
        return run_blocking(self as Io, make_dir_path, .{path});
    }

    // 目录里的条目（不含 . 和 ..）；名字从 a 分配，用完 free_dir
    @also_called("listdir", "list_dir", "scandir", "readdir", "open_dir", "iterate_dir", "entries")
    fn read_dir(self: *Self, a: mem.Allocator, path: []const u8) ![]DirEntry {
        // 交给的那个线程不碰 a：这边等的时候，循环上别的协程也许正从同一个区里要内存（区没有锁）
        const theirs = mem.c_allocator();
        const got = try run_blocking(self as Io, read_dir_path, .{ theirs, path });
        defer free_dir(theirs, got);
        const mine = mem.alloc(a, DirEntry, got.len);
        for *x, e in mine, got { x.* = .{ .name = mem.dupe(a, u8, e.name), .is_dir = e.is_dir, .stat = e.stat }; }
        return mine;
    }

    // 路径实际指到哪：符号链接、Windows 的联接走到头，. 和 .. 去掉，分隔符是 /；从 a 分配。路径不在是 error.not_found。
    // 判断两个路径是不是同一个文件、同一个文件夹用（io.path.absolute 只按文字规整）
    @also_called("canonicalize", "resolve")
    fn real_path(self: *Self, a: mem.Allocator, path: []const u8) ![]u8 {
        const theirs = mem.c_allocator(); // 同 read_dir
        const got = try run_blocking(self as Io, real_path_of, .{ theirs, path });
        defer mem.free(theirs, got);
        return mem.dupe(a, u8, got);
    }

    // 文件的建议锁（File.lock / try_lock 经它）：wait 时等到拿到（事件版的在 evented.bsl：不占线程），不等时别人占着给 false
    fn lock_file(self: *Self, f: File, kind: LockKind, wait: bool) !bool {
        if (!wait) return lock_os(f, kind, false);
        return run_blocking(self as Io, lock_os, .{ f, kind, true });
    }

    // File.len / set_len / sync 经它们（落盘要等盘，事件版不占循环）
    fn file_len(self: *Self, f: File) !u64 {
        _ = self;
        return os_file_len(f);
    }

    fn set_file_len(self: *Self, f: File, n: u64) !void {
        return run_blocking(self as Io, os_set_file_len, .{ f, n });
    }

    fn sync_file(self: *Self, f: File) !void {
        return run_blocking(self as Io, os_sync_file, .{f});
    }

    /// 文件夹里的新建、改名、删除落到盘上：返回以后断电，名字也还是新的。自己写日志、数据库这类文件的要它——新建一个文件、换上去一个，
    /// 光 File.sync 只保证内容在（POSIX；write_atomic 的 durable 已经做了）。空的是当前文件夹
    @also_called("fsync_dir", "sync_directory", "fsync_directory", "flush_dir")
    fn sync_dir(self: *Self, path: []const u8) !void {
        return run_blocking(self as Io, os_sync_dir, .{if (path.len == 0) "." else path});
    }

    fn unlock_file(self: *Self, f: File) void {
        _ = self;
        os_unlock_file(f);
    }

    /// 打开一个文件从头写：没有就建，有了就清空。整个写完的用 io.write_file；要读、接着写的用 open
    @also_called("create_file", "open_write")
    pub fn create(self: *Self, path: []const u8) !File {
        return self.open(path, .{ .read = false, .write = true, .create = true, .truncate = true });
    }

    // 建目录，连上面缺的几层；已经有了不算错（同 mkdir -p、Zig 的 makePath）。空的就是当前目录：path.parent("a.txt") 直接给它就行
    @also_called(
        "makedirs", "mkdir_all", "create_dir_all", "make_dirs", "make_dir_path", "mkdir_p", "ensure_dir", "create_dirs",
        "make_dir_all", "make_all_dirs", "make_dirs_all", "create_dir_recursive", "mkdirs"
    )
    pub fn make_path(self: *Self, path: []const u8) !void {
        if (path.len == 0) return;
        // 多半已经有了：先问一声（往一个文件夹里写很多文件时每次都叫它，从盘符起一层层试是十来次系统调用）
        if (self.stat(path)) |s| { if (s.is_dir) return; return error.not_dir; } else |_| {}
        var at = path.len; // 从最里面往外找建得起来的那一层，再往里补
        while (true) {
            self.make_dir(path[0..at]) catch |e| {
                if (e == error.already_exists) break; // 别的线程刚建的，或者找到了已经有的那层
                if (e != error.not_found) return e;
                at = outer(path[0..at]) ?? return e;
                continue;
            };
            break;
        }
        while (at < path.len) {
            at += 1;
            while (at < path.len and !is_slash(path[at])) { at += 1; }
            if (is_slash(path[at - 1])) continue; // a//b、末尾多一个 /
            self.make_dir(path[0..at]) catch |e| {
                if (e != error.already_exists) return e;
            };
        }
    }

    // 删掉整个目录树（文件也行）；不在了不算错（同 rm -rf、Zig 的 deleteTree）。a 只在读目录时临时用
    @also_called("rmtree", "remove_all", "remove_dir_all")
    pub fn delete_tree(self: *Self, a: mem.Allocator, path: []const u8) !void {
        if (path.len == 0) return error.invalid_path; // 多半是没填上：不当成当前目录
        const entries = self.read_dir(a, path) catch |e| {
            if (e == error.not_found) return;
            if (e == error.not_dir) return self.delete(path); // 是文件
            return e;
        };
        const removed = self.delete_entries(a, path, entries);
        free_dir(a, entries);
        try removed;
        self.delete(path) catch |e| {
            if (e != error.not_found) return e;
        };
    }

    fn delete_entries(self: *Self, a: mem.Allocator, path: []const u8, entries: []DirEntry) !void {
        for e in entries {
            const child = join_rel(a, path, e.name);
            const removed = if (e.is_dir) self.delete_tree(a, child) else self.delete(child);
            mem.free(a, child);
            try removed;
        }
    }

    // 睡 d（被取消时提前醒、返回 error.canceled）
    pub fn sleep(self: *Self, d: time.Duration) !void {
        if (self.perform(.{ .sleep = d }).is_canceled()) return error.canceled;
    }

    /// 睡到 t（过了就马上回来）。照点做的循环用它，不用 sleep：每轮睡“到下一个点”，干活花的时间不会越攒越晚——
    ///     for k in [0..100) { try fs.sleep_until(begun + step * k); … }
    pub fn sleep_until(self: *Self, t: time.Instant) !void {
        return self.sleep(t.left());
    }

    // 等 *addr 不是 expect 了或者被叫醒（可能假醒，调用方再查）；不响应取消
    pub fn futex_wait(self: *Self, addr: *const u32, expect: u32) void {
        _ = self.perform(.{ .futex_wait = .{ .addr, .expect } });
    }

    // 同 futex_wait，所在的协程被取消时不等了、返回 error.canceled（阻塞版的线程打不断：一直等到叫醒）
    pub fn futex_wait_or_cancel(self: *Self, addr: *const u32, expect: u32) !void {
        if (self.perform(.{ .futex_wait = .{ .addr, .expect, .cancelable = true } }).is_canceled())
            return error.canceled;
    }

    // 最多等 d：到时间和叫醒一样返回，调用方自己看条件、看钟；stops：所在的协程被取消时不等了
    pub fn futex_wait_within(self: *Self, addr: *const u32, expect: u32, d: time.Duration, stops: bool) !void {
        if (self.perform(.{ .futex_wait = .{ .addr, .expect, .cancelable = stops, .within = d } }).is_canceled())
            return error.canceled;
    }

    pub fn tcp_accept(self: *Self, l: Socket) !Socket {
        return self.perform(.{ .accept = l }).sock;
    }

    pub fn tcp_connect(self: *Self, addr: Address) !Socket {
        return self.perform(.{ .connect = .{ .to = addr } }).sock;
    }

    // 同 tcp_connect，最多等 d（系统自己等二十秒到两分钟）：到了还没连上的报 timed_out
    pub fn tcp_connect_within(self: *Self, addr: Address, d: time.Duration) !Socket {
        return self.perform(.{ .connect = .{ .to = addr, .within = d } }).sock;
    }

    // 收进 buf，返回收了几个（0 是对方关了）
    pub fn sock_recv(self: *Self, s: Socket, buf: []u8) !usize {
        return self.perform(.{ .recv = .{ .s, .buf } }).sent;
    }

    // 同 sock_recv，最多等 d：到了还没有来的报 timed_out（没有收走什么，可以接着收）
    pub fn sock_recv_within(self: *Self, s: Socket, buf: []u8, d: time.Duration) !usize {
        return self.perform(.{ .recv = .{ .s, .buf, .within = d } }).sent;
    }

    // 发一些，返回发了几个
    pub fn sock_send(self: *Self, s: Socket, data: []const u8) !usize {
        return self.perform(.{ .send = .{ .s, .data } }).sent;
    }

    // 同 sock_send，最多等 d（对面一直不收，这边攒满了就发不动）：timed_out 以后发出去多少不知道，连接只能关掉
    pub fn sock_send_within(self: *Self, s: Socket, data: []const u8, d: time.Duration) !usize {
        return self.perform(.{ .send = .{ .s, .data, .within = d } }).sent;
    }

    pub fn local_accept(self: *Self, l: Socket) !Socket {
        return self.perform(.{ .local_accept = l }).sock;
    }

    pub fn local_connect(self: *Self, path: []const u8) !Socket {
        return self.perform(.{ .local_connect = path }).sock;
    }

    pub fn udp_send_to(self: *Self, s: Socket, data: []const u8, to: Address) !usize {
        return self.perform(.{ .send_to = .{ .s, .data, .to } }).sent;
    }

    pub fn udp_recv_from(self: *Self, s: Socket, buf: []u8) !Datagram {
        return self.perform(.{ .recv_from = .{ .s, .buf } }).dgram;
    }

    // 同 udp_recv_from，最多等 d：timed_out
    pub fn udp_recv_from_within(self: *Self, s: Socket, buf: []u8, d: time.Duration) !Datagram {
        return self.perform(.{ .recv_from = .{ .s, .buf, .within = d } }).dgram;
    }

    // 读一批原始的文件变化（0 是系统的缓冲满了）
    // within：最多等多久，到时间是 error.timed_out
    pub fn watch_read(self: *Self, h: i64, buf: []u8, recursive: bool, within: ?time.Duration = null) !usize {
        return self.perform(.{ .watch_read = .{ .h, .buf, .recursive, .within } }).n;
    }

    // 在另一个线程上跑 start(ctx)，跑完再回来（事件版让出等它、不卡循环；阻塞版就在调用的线程上跑）。平常用 io.run_blocking
    pub fn call_blocking(self: *Self, start: *fn (?*anyopaque) void, ctx: ?*anyopaque) void {
        _ = self.perform(.{ .call = .{ .start, .ctx } });
    }

    // 等子进程结束、收掉它，返回退出码（取消了就结束它：见 Child.wait）
    pub fn process_wait(self: *Self, c: *Child) u32 {
        return self.perform(.{ .process_wait = c }).exit;
    }
};

// ---------------------------------------------------------------- 操作

//*
一个要等的 IO 操作：要做什么、做完的结果、实现私用的一块。Io.submit 收它、在调用的地方等完——事件版在循环的协程里让出、
不在协程里阻塞地做；阻塞版直接做。Op 等完以前不能挪（OVERLAPPED 这些在 sys 里）
*//
pub const Op = struct {
    req: Req,
    res: Res = .done,
    sys: OpSys = undefined,
};

// 顺序读写：接着文件的位置（不给偏移）
pub const no_offset: u64 = 0xFFFFFFFFFFFFFFFF;

pub const Req = union(enum) {
    sleep: time.Duration,
    futex_wait: FutexReq,
    read: ReadReq, // 偏移是 no_offset 时顺序读
    write: WriteReq,
    accept: Socket, // TCP
    connect: ConnectReq,
    recv: RecvReq,
    send: SendReq,
    local_accept: Socket,
    local_connect: []const u8,
    send_to: SendToReq,
    recv_from: RecvReq,
    watch_read: WatchReq,
    lock: LockReq, // 等文件锁
    process_wait: *Child,
    call: CallReq, // 交给另一个线程跑 start(ctx)
};

pub const FutexReq = struct { addr: *const u32, expect: u32, cancelable: bool = false, within: ?time.Duration = null };
pub const ReadReq = struct { f: File, buf: []u8, offset: u64 };
pub const WriteReq = struct { f: File, data: []const u8, offset: u64 };
pub const RecvReq = struct { s: Socket, buf: []u8, within: ?time.Duration = null }; // within：最多等多久
pub const SendReq = struct { s: Socket, data: []const u8, within: ?time.Duration = null };
pub const ConnectReq = struct { to: Address, within: ?time.Duration = null };
pub const SendToReq = struct { s: Socket, data: []const u8, to: Address };
pub const WatchReq = struct { h: i64, buf: []u8, recursive: bool, within: ?time.Duration = null };
pub const LockReq = struct { f: File, kind: LockKind };
pub const CallReq = struct { start: *fn (?*anyopaque) void, ctx: ?*anyopaque };

pub const Res = union(enum) {
    done, // 没有结果的（futex_wait、call）、睡够了
    canceled, // 睡的时候被取消了
    n: !usize, // 文件的读写、watch_read、lock（拿到了是 0）
    sent: !usize, // 套接字的收发
    sock: !Socket, // accept / connect
    dgram: !Datagram,
    exit: u32, // 子进程的退出码

    pub fn is_canceled(self: Res) bool {
        return switch (self) {
            .canceled => true,
            else => false,
        };
    }

    // 出了什么错
    pub fn failure(self: Res) ?anyerror {
        switch (self) {
            .n, .sent => |x| { if (x) |_| {} else |e| return e; },
            .sock => |x| { if (x) |_| {} else |e| return e; },
            .dgram => |x| { if (x) |_| {} else |e| return e; },
            else => {},
        }
        return null;
    }
};

// 实现私用的一块（事件版的 EvOp 放在这：OVERLAPPED、叫醒谁、地址的缓冲）
pub const OpSys = struct { words: [56]u64 };

// 阻塞地做一个操作：阻塞版的 submit；事件版在循环外、交给常驻线程时也用
pub fn do_blocking(req: Req) Res {
    switch (req) {
        .sleep => |d| {
            sleep_thread(d);
            return .done;
        },
        .futex_wait => |w| {
            _ = sync.futex_wait(w.addr, w.expect, if (w.within) |d| d.ns else null);
            return .done;
        },
        .read => |r| return .{ .n = if (r.offset == no_offset) read_sync(r.f, r.buf)
            else read_at_sync(r.f, r.buf, r.offset) },
        .write => |w| return .{ .n = if (w.offset == no_offset) write_sync(w.f, w.data)
            else write_at_sync(w.f, w.data, w.offset) },
        .accept => |l| return .{ .sock = tcp_accept_sync(l) },
        .connect => |c| return .{ .sock = if (c.within) |d| connect_within_sync(c.to, d) else tcp_connect_sync(c.to) },
        .recv => |r| return .{ .sent = if (r.within) |d| recv_within_sync(r.s, r.buf, d) else recv_sync(r.s, r.buf) },
        .send => |s| return .{ .sent = if (s.within) |d| send_within_sync(s.s, s.data, d) else send_sync(s.s, s.data) },
        .local_accept => |l| return .{ .sock = local_accept_sync(l) },
        .local_connect => |p| return .{ .sock = local_connect_sync(p) },
        .send_to => |s| return .{ .sent = send_to_sync(s.s, s.data, s.to) },
        .recv_from => |r| return .{
            .dgram = if (r.within) |d| recv_from_within_sync(r.s, r.buf, d) else recv_from_sync(r.s, r.buf)
        },
        .watch_read => |w| return .{ .n = watch_read_sync(w.h, w.buf, w.recursive, w.within) },
        .lock => |l| return .{ .n = if (lock_os(l.f, l.kind, true)) |_| 0 else |e| e },
        .process_wait => |c| return .{ .exit = wait_blocking(c) },
        .call => |c| {
            c.start(c.ctx);
            return .done;
        },
    }
}

// 这个操作能带着 error.canceled 回来吗：等 futex（没说能取消的）、call、等子进程的不能（子进程是被结束掉）（事件版、模拟的调度共用，sched.bsl）
pub fn cancelable(req: Req) bool {
    return switch (req) {
        .futex_wait => |w| w.cancelable,
        .call, .process_wait => false,
        else => true,
    };
}

// 所在的单元被取消了时这个操作给的结果（call、process_wait 不响应取消，不会走到这）
pub fn canceled_res(req: Req) Res {
    return if (req in .{ .sleep, .futex_wait }) .canceled else failed_res(req, error.canceled);
}

// 这个操作出了 why 的错
pub fn failed_res(req: Req, why: anyerror) Res {
    return switch (req) {
        .read, .write, .watch_read, .lock => .{ .n = why },
        .recv, .send, .send_to => .{ .sent = why },
        .accept, .connect, .local_accept, .local_connect => .{ .sock = why },
        .recv_from => .{ .dgram = why },
        else => .done,
    };
}

// ---------------------------------------------------------------- 在 Io 上的辅助

// 在另一个线程上跑 f(args…) 拿它的返回值：事件版让出协程等它（调 SQLite 这类阻塞的 C 库、DNS 不卡事件循环），阻塞版就地跑。
// 参数拷进去；等的时候不响应取消（另一个线程上的函数打不断）。f 在另一个线程上：别把几个协程共用的区（mem.Arena，没有锁）交给它
pub fn run_blocking(io: Io, f: $F, @like(F) args: $A = .{}) #return_type(F) {
    var job = Blocked(F, A){ .f, .args, .result = undefined, .here = thread.current_id() };
    io.call_blocking(Blocked(F, A).entry, &job);
    job.trail.adopt(); // 那边出的错：经过哪几处、说的是哪个文件，一起接过来
    job.trail.deinit();
    return job.result;
}

const Blocked(F: type, A: type) = struct {
    f: F,
    args: A,
    result: #return_type(F),
    here: u64, // 在等的线程
    trail: thread.Trail = .{},

    fn entry(p: ?*anyopaque) void {
        const self = p.! as *Self;
        if (#return_type(F) == void) {
            #call(self.f, self.args);
        } else {
            self.result = #call(self.f, self.args);
            if (self.here != thread.current_id()) self.trail = thread.Trail.pack(&self.result);
        }
    }
};

/// 一个文件整个映射进来只读，当一段内存用（mmap、MapViewOfFile）：不先拷一份，碰到哪一页系统才去读哪一页，比内存还大的也行。
///     var f = try io.MappedFile.open(fs, "words.db");
///     defer f.deinit();
///     … f.bytes …
/// 打开那会儿有多长就是多长。别人正把它截短的文件别这样读：POSIX 上碰到没了的那几页进程就完了（Windows 不让别人截）。
/// 小文件用 read_file 更快；碰到没读进来的页会等盘，事件循环里的协程要大片地读也用 read_file
@also_called("Mmap", "MemoryMappedFile", "MappedMemory")
pub const MappedFile = struct {
    bytes: []const u8,
    mapped: bool = false, // 不是的话是读进来的（没有映射可用）

    pub fn open(io: Io, path: []const u8) !MappedFile {
        const f = try io.open(path, .{});
        defer io.close(f);
        return f.map(io);
    }

    pub fn deinit(self: *MappedFile) void {
        if (self.mapped) os_unmap_file(self.bytes)
        else if (self.bytes.len != 0) mem.free(mem.c_allocator(), #const_cast(self.bytes));
        self.* = .{ .bytes = "" };
    }
};

// 整个文件读进来（从 a 分配）
@also_called("read_to_string", "read_text", "read_bytes")
pub fn read_file(io: Io, a: mem.Allocator, path: []const u8) ![]u8 {
    const f = try io.open(path, .{});
    defer io.close(f);
    return f.read_all(io, a);
}

// 写整个文件（没有就建、有就清空）
@also_called("write", "write_text", "write_bytes", "save")
pub fn write_file(io: Io, path: []const u8, data: []const u8) !void {
    return write_whole(io, path, data, .{});
}

fn write_whole(io: Io, path: []const u8, data: []const u8, how: Replace) !void {
    const f = try io.open(
        path, .{ .read = false, .write = true, .create = true, .truncate = true, .executable = how.executable }
    );
    defer io.close(f);
    try f.write_all(io, data);
    if (how.durable) try f.sync(io);
}

// 拷一个文件（目标没有就建、有就换掉）：一段段地拷，多大的文件都不全读进来
@also_called("copy", "copyfile", "copy_to")
pub fn copy_file(io: Io, from: []const u8, to: []const u8) !void {
    const src = try io.open(from, .{});
    defer io.close(src);
    const dest = try io.create(to);
    defer io.close(dest);
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = try io.read(src, &buf);
        if (n == 0) return;
        try dest.write_all(io, buf[0..n]);
    }
}

// 路径在不在 / 是不是目录 / 是不是文件：stat 不出来的都当不在（要分清没有和没权限、读不了的直接用 io.stat）
pub fn exists(io: Io, path: []const u8) bool {
    _ = io.stat(path) catch return false;
    return true;
}

pub fn is_dir(io: Io, path: []const u8) bool {
    const s = io.stat(path) catch return false;
    return s.is_dir;
}

pub fn is_file(io: Io, path: []const u8) bool {
    const s = io.stat(path) catch return false;
    return !s.is_dir;
}

// walk 的 skip 看到的一项：相对 root 的路径（分隔符是 /）、名字、是不是文件夹
pub const WalkEntry = struct {
    path: []const u8,
    name: []const u8,
    is_dir: bool,
};

// 文件夹 root 下所有的文件（递归，同 Zig 的 Dir.walk；2026-12-13 从编译器里收拢来的：explain、fmt / fix、包的哈希各写过一份）：
// 给相对 root 的路径（分隔符是 /），按字节的字典序排好；skip 给 true 的不要（文件夹就整个不进去），它是闭包：要看别的
// （根在哪、文件夹里有什么）就写 |e| => … 带进来，不要记在全局变量里（几个线程同时走会串）。root 读不了是错误，
// 里面读不了的文件夹跳过。结果和每个路径都从 a 分配（free_walk 放）
pub fn walk(io: Io, a: mem.Allocator, root: []const u8, skip: ?Fn(WalkEntry) bool = null) ![][]u8 {
    var found = try walk_all(io, a, root, skip);
    defer found.deinit(a);
    const paths = mem.alloc(a, []u8, found.items.len);
    for *p, x in paths, found.items { p.* = x.path; }
    paths.sort();
    return paths;
}

/// walk_files 找到的一个文件
pub const FoundFile = struct {
    path: []u8, // 相对 root 的，分隔符是 /
    size: u64,
    modified_ns: i64, // Unix 时间（纳秒）
};

/// 同 walk，连每个文件的大小、修改时间一起给（按路径排好）：Windows 列目录时就有，比拿着路径一个个 io.stat 快几十倍；
/// 别的系统照样一个个问。Windows 上正开着写的文件，列出来的大小可能还是旧的。free_files 放
@also_called("rglob", "walk_stat", "list_files", "file_list")
pub fn walk_files(io: Io, a: mem.Allocator, root: []const u8, skip: ?Fn(WalkEntry) bool = null) ![]FoundFile {
    var found = try walk_all(io, a, root, skip);
    defer found.deinit(a);
    var out: collections.RawList(FoundFile) = .{};
    for x in found.items {
        const s = x.stat ?? (stat_under(io, a, root, x.path) catch { // 刚删掉的
            mem.free(a, x.path);
            continue;
        });
        out.push(a, .{ .path = x.path, .size = s.size, .modified_ns = s.modified_ns });
    }
    out.items.sort_by(|x, y| => x.path.compare(y.path) < 0);
    return out.to_owned_slice(a);
}

fn stat_under(io: Io, a: mem.Allocator, root: []const u8, rel: []const u8) !Stat {
    const full = join_rel(a, root, rel);
    defer mem.free(a, full);
    return io.stat(full);
}

pub fn free_files(a: mem.Allocator, files: []FoundFile) void {
    for f in files { mem.free(a, f.path); }
    mem.free(a, files);
}

const Found = struct { path: []u8, stat: ?Stat };

/// 按通配找文件：for f in try fs.glob(io, a, "posts/**/*.md")——* 不跨文件夹、**/ 是任意几层、? 一个字、[abc] 其中一个
///（std.core.text.glob）。给的路径带着前面写死的那段，能直接打开；分隔符是 /，按字节的字典序排好；点开头的文件、文件夹
/// 只有写明了（.github/**）才算。那个文件夹没有就是一个也没有。结果从 a 分配（free_walk 放）
@also_called("find_files", "glob_files", "iglob", "list_files", "match_files", "globby")
pub fn glob(io: Io, a: mem.Allocator, pattern: []const u8) ![][]u8 {
    const slashed: []const u8 = if (builtin.os == .windows) pattern.replace(a, "\\", "/") else pattern; // path.join 出来的是哪种都行
    defer if (builtin.os == .windows) mem.free(a, #const_cast(slashed));
    var cut: usize = 0; // 写死的那段到哪：头一个通配前面最后的 /
    for c, i in slashed, [0..) {
        if (c in .{ '*', '?', '[', '\\' }) break;
        if (c == '/') cut = i + 1;
    }
    const .{ dir, rest } = .{ slashed[0..cut], slashed[cut..] };
    const deep = rest.contains("**");
    const levels = rest.count("/");
    const hidden = rest.starts_with(".") or rest.contains("/.");
    const found = walk(io, a, if (cut == 0) "." else dir, |e| => {
        if (e.name.starts_with(".") and !hidden) return true;
        if (e.is_dir) return !deep and e.path.count("/") >= levels; // 比写的还深的文件夹不用进去
        return !matches(rest, e.path);
    }) catch |e| {
        return if (e == error.not_found) mem.alloc(a, []u8, 0) else e;
    };
    if (cut != 0) for *p in found {
        const whole = fmt.alloc_print(a, $"{dir}{p.*}");
        mem.free(a, p.*);
        p.* = whole;
    }
    return found;
}

fn walk_all(io: Io, a: mem.Allocator, root: []const u8, skip: ?Fn(WalkEntry) bool) !collections.RawList(Found) {
    var out: collections.RawList(Found) = .{};
    errdefer {
        for x in out.items { mem.free(a, x.path); }
        out.deinit(a);
    }
    try walk_into(io, a, root, "", skip, &out);
    return out;
}

pub fn free_walk(a: mem.Allocator, paths: [][]u8) void {
    for p in paths { mem.free(a, p); }
    mem.free(a, paths);
}

fn walk_into(
    io: Io, a: mem.Allocator, root: []const u8, rel: []const u8, skip: ?Fn(WalkEntry) bool,
    out: *collections.RawList(Found)
) !void {
    const dir = if (rel.len == 0) (mem.dupe(a, u8, root)) else join_rel(a, root, rel);
    const listing = io.read_dir(a, dir);
    mem.free(a, dir);
    const entries = listing catch |e| {
        if (rel.len == 0) return e;
        return;
    };
    const result = walk_entries(io, a, root, rel, skip, out, entries);
    free_dir(a, entries);
    return result;
}

fn walk_entries(
    io: Io, a: mem.Allocator, root: []const u8, rel: []const u8, skip: ?Fn(WalkEntry) bool,
    out: *collections.RawList(Found), entries: []DirEntry
) !void {
    for e in entries {
        const path = if (rel.len == 0) mem.dupe(a, u8, e.name) else join_rel(a, rel, e.name);
        if (skip) |f| {
            if (f(.{ .path, .name = e.name, .is_dir = e.is_dir })) {
                mem.free(a, path);
                continue;
            }
        }
        if (e.is_dir) {
            const nested = walk_into(io, a, root, path, skip, out);
            mem.free(a, path);
            try nested;
        } else {
            out.push(a, .{ .path, .stat = e.stat });
        }
    }
}

fn is_slash(c: u8) bool {
    return c == '/' or c == '\\';
}

// 外面那一层到哪为止；到了根、盘符就没有了
fn outer(path: []const u8) ?usize {
    var n = path.len;
    while (n > 0 and is_slash(path[n - 1])) { n -= 1; }
    while (n > 0 and !is_slash(path[n - 1])) { n -= 1; }
    while (n > 0 and is_slash(path[n - 1])) { n -= 1; }
    return if (n == 0 or path[n - 1] == ':') null else n;
}

fn join_rel(a: mem.Allocator, x: []const u8, y: []const u8) []u8 {
    const sep = if (x.ends_with("/") or x.ends_with("\\")) "" else "/";
    const out = mem.alloc(a, u8, x.len + sep.len + y.len);
    mem.copy(out, x);
    mem.copy(out[x.len..], sep);
    mem.copy(out[x.len + sep.len ..], y);
    return out;
}

// 临时文件的编号：几个线程 / 进程同时写同一个文件时各用各的临时文件（只差在换上去的先后）
@align(8) var tmp_serial: u64 = 0;

/// 原子地替换：同目录写一个临时文件，再改名换掉（编辑器、热重载读的时候读不到写了一半的）。
/// durable：换上去以前先落盘，断电以后要么是旧的、要么是整个新的，返回以后一定是新的（配置、存档要它；慢，编译的产物不用）
@also_called("write_file_atomic", "atomic_write", "replace_file", "write_atomically")
pub fn write_atomic(io: Io, a: mem.Allocator, path: []const u8, data: []const u8, durable: bool = false) !void {
    return write_replacing(io, a, path, data, .{ .durable });
}

// 写一个可执行文件（链接器的产物）：同 write_atomic，先写临时文件再换上去——正在跑的程序不能就地改写（Linux 报 ETXTBSY）
pub fn write_executable(io: Io, a: mem.Allocator, path: []const u8, data: []const u8) !void {
    return write_replacing(io, a, path, data, .{ .executable = true });
}

const Replace = struct { executable: bool = false, durable: bool = false };

fn write_replacing(io: Io, a: mem.Allocator, path: []const u8, data: []const u8, how: Replace) !void {
    var out = try AtomicFile.create(io, a, path, how);
    defer out.deinit();
    try out.write(data);
    return out.commit();
}

/// 一段段地写，commit 了才整个换上去（大的导出、备份、下载）：在那以前别人看到的还是旧的，没有就是没有；中途出了错、没 commit 就
/// deinit 的不留半个。整份都在手里的用 write_atomic。
///
///     var out = try io.AtomicFile.create(fs, a, "backup.tar.zst");
///     defer out.deinit();
///     try out.write(bytes);      // 不缓冲；零碎地写时外面包一层：io.BufferedWriter.init(out.writer(), &buf)
///     try out.commit();
@also_called("PendingFile", "NamedTempFile", "NamedTemporaryFile", "SafeFileWriter")
pub const AtomicFile = struct {
    io: Io,
    a: mem.Allocator,
    file: File,
    path: []u8,
    tmp: []u8, // 同一个文件夹里的临时文件：路径.bs-tmp-<时间和编号的十六进制>（几个写的同时写同一个路径也不撞）
    durable: bool,
    done: bool = false,

    pub fn create(io: Io, a: mem.Allocator, path: []const u8, how: Replace = .{}) !AtomicFile {
        const unique = time.Instant.now().ns ^ (#atomic_rmw(&tmp_serial, .add, 1, .relaxed) *% 0x9E3779B97F4A7C15);
        const tmp = fmt.alloc_print(a, $"{path}.bs-tmp-{unique:016x}");
        errdefer mem.free(a, tmp);
        const file = try io.open(
            tmp, .{ .read = false, .write = true, .create = true, .truncate = true, .executable = how.executable }
        );
        return .{ .io, .a, .file, .path = mem.dupe(a, u8, path), .tmp, .durable = how.durable };
    }

    pub fn write(self: *AtomicFile, bytes: []const u8) !void {
        return self.file.write_all(self.io, bytes);
    }

    pub fn writer(self: *AtomicFile) Writer {
        return self as Writer;
    }

    /// 写完了，换上去。之后只剩 deinit 能调
    pub fn commit(self: *AtomicFile) !void {
        if (self.durable) try self.file.sync(self.io);
        self.file.close(self.io);
        self.done = true;
        self.io.rename(self.tmp, self.path) catch |e| {
            self.io.delete(self.tmp) catch {};
            return e;
        };
        if (self.durable) try self.io.sync_dir(parent(self.path));
    }

    pub fn deinit(self: *AtomicFile) void {
        if (!self.done) {
            self.file.close(self.io);
            self.io.delete(self.tmp) catch {};
        }
        mem.free(self.a, self.path);
        mem.free(self.a, self.tmp);
    }
};

// 放掉 read_dir 给的
pub fn free_dir(a: mem.Allocator, entries: []DirEntry) void {
    for e in entries { mem.free(a, e.name); }
    mem.free(a, entries);
}

// ---------------------------------------------------------------- 阻塞版

pub const Blocking = struct {
    pub fn open(self: *Blocking, path: []const u8, opts: OpenOptions) !File {
        _ = self;
        return open_file(path, opts, opts.positional);
    }

    pub fn close(self: *Blocking, f: File) void {
        _ = self;
        close_file(f);
    }

    // 就地做完
    pub fn submit(self: *Blocking, op: *Op) void {
        _ = self;
        op.res = do_blocking(op.req);
    }

    // 一个新线程（跑完自己收拾）；没有取消用的句柄
    pub fn spawn(self: *Blocking, start: *fn (?*anyopaque) void, ctx: ?*anyopaque) !?*anyopaque {
        _ = self;
        var t = try thread.spawn(heap.gpa(), .{}, call_start, .{ start, ctx });
        t.detach();
        return null;
    }

    // 阻塞版不会拿到句柄（spawn 给的是空）
    pub fn cancel(self: *Blocking, unit: *anyopaque) void {
        _ = self;
        _ = unit;
    }

    pub fn futex_wake(self: *Blocking, addr: *const u32, all: bool) void {
        _ = self;
        sync.futex_wake(addr, all);
    }

    pub fn tcp_listen(self: *Blocking, addr: Address) !Socket {
        _ = self;
        return tcp_listen_sync(addr);
    }

    pub fn local_listen(self: *Blocking, path: []const u8) !Socket {
        _ = self;
        return local_listen_sync(path);
    }

    pub fn udp_bind(self: *Blocking, addr: Address) !Socket {
        _ = self;
        return udp_bind_sync(addr);
    }

    pub fn udp_bind_shared(self: *Blocking, addr: Address) !Socket {
        _ = self;
        return udp_bind_sync(addr, true);
    }

    pub fn close_socket(self: *Blocking, s: Socket) void {
        _ = self;
        if (builtin.os != .windows) sock_abort(s); // 别的线程正在它上面收、等连进来的：光关句柄叫不醒它们（Windows 上关就叫得醒）
        close_sock(s);
    }

    pub fn watch_open(self: *Blocking, path: []const u8) !i64 {
        _ = self;
        return watch_open_path(path);
    }

    pub fn process_spawn(self: *Blocking, cmd: *const Command) !Child {
        _ = self;
        return spawn_child(cmd, false);
    }

    pub fn process_kill(self: *Blocking, c: *Child) void {
        _ = self;
        kill_child(c);
    }
};

fn call_start(start: *fn (?*anyopaque) void, ctx: ?*anyopaque) void {
    start(ctx);
}

// 让当前线程睡 d（阻塞版的 sleep；事件版在协程外面时也用）
pub fn sleep_thread(d: time.Duration) void {
    os_sleep_thread(d);
}

var blocking_state: Blocking = .{};

/// 阻塞版的 Io（读写直接阻塞调用的线程）：命令行工具、脚本直接拿它当第一个参数
@also_called("host", "os", "cwd", "real_fs", "std_io", "default_io")
pub fn blocking() Io {
    return &blocking_state as Io;
}

// ---------------------------------------------------------------- 两个版本共用的同步实现（事件版在循环外、交给常驻线程时也用）
// 按系统的实现在 fs_os.windows.bsl / fs_os.posix.bsl（os_ 开头的，build.md 第 1 节的按目标挑实现）

pub fn close_file(f: File) void {
    os_close_file(f);
}

pub fn read_sync(f: File, buf: []u8) !usize {
    return os_read_sync(f, buf);
}

pub fn write_sync(f: File, data: []const u8) !usize {
    return os_write_sync(f, data);
}

pub fn read_at_sync(f: File, buf: []u8, offset: u64) !usize {
    return os_read_at_sync(f, buf, offset);
}

pub fn write_at_sync(f: File, data: []const u8, offset: u64) !usize {
    return os_write_at_sync(f, data, offset);
}

extern fn bs_error_about(text: [*]const u8, n: usize) void;

// 出了错记下碰的是哪个路径：main 带着 error.not_found 退出时说得出是哪个文件
fn about(path: []const u8) void {
    bs_error_about(path.ptr, path.len);
}

// 打开：overlapped 是 Windows 的 FILE_FLAG_OVERLAPPED（事件版接 IOCP；这样的句柄没有文件位置，读写都要给偏移）
pub fn open_file(path: []const u8, opts: OpenOptions, overlapped: bool) !File {
    errdefer about(path);
    var f = try os_open_file(path, opts, overlapped);
    f.positional = opts.positional;
    return f;
}

pub fn stat_path(path: []const u8) !Stat {
    errdefer about(path);
    return os_stat_path(path);
}

pub fn touch_path(path: []const u8, at: ?i64 = null) !void {
    errdefer about(path);
    return os_touch_path(path, at);
}

pub fn delete_path(path: []const u8) !void {
    errdefer about(path);
    return os_delete_path(path);
}

pub fn rename_path(from: []const u8, to: []const u8) !void {
    errdefer about(from);
    return os_rename_path(from, to);
}

// ---------------------------------------------------------------- 回收站

// 移进回收站（之后能在系统的回收站里找回来；不是永久删）。path 要是绝对路径（相对的先 io.path.absolute）。
// Windows 走 shell32 的 SHFileOperationW（用到时才载 shell32，不让每个程序启动都载它）；
// Linux 照 freedesktop 的回收站规范：挪进 $XDG_DATA_HOME/Trash/files（默认 ~/.local/share/Trash），info 里记一份从哪来、几时删的；
// macOS 挪进 ~/.Trash（访达的“放回原处”不认它，文件在废纸篓里）。
// 做不到的——没有家目录、和回收站不在同一个盘、这个系统没有回收站——是 error.unsupported：调用方决定要不要改成永久删
pub fn trash_path(a: mem.Allocator, path: []const u8) !void {
    if (builtin.os == .windows) return os_trash_path(path);
    if (path.len < 2 or path[0] != '/') return error.invalid_path;
    _ = try os_stat_path(path); // 没有这个文件：not_found
    const mac = builtin.os == .macos;
    const bin = (try trash_folder(a, mac)) ?? return error.unsupported;
    defer mem.free(a, bin);
    const files = if (mac) mem.dupe(a, u8, bin) else fmt.alloc_print(a, $"{bin}/files");
    defer mem.free(a, files);
    const info = fmt.alloc_print(a, $"{bin}/info");
    defer mem.free(a, info);
    var fs = blocking();
    fs.make_path(files) catch return error.unsupported;
    if (!mac) fs.make_path(info) catch return error.unsupported;
    var end = path.len;
    while (end > 1 and path[end - 1] == '/') end -= 1;
    var start = end;
    while (start > 0 and path[start - 1] != '/') start -= 1;
    const name = path[start..end];
    // 回收站里已经有同名的：加上“ 2”“ 3”……
    var n: u32 = 1;
    while (n < 10000) : (n += 1) {
        const leaf = if (n == 1) fmt.alloc_print(a, $"{name}") else fmt.alloc_print(a, $"{name} {n}");
        defer mem.free(a, leaf);
        const to = fmt.alloc_print(a, $"{files}/{leaf}");
        defer mem.free(a, to);
        const taken = if (os_stat_path(to)) |_| true else |_| false;
        if (taken) continue;
        if (mac) return moved_to_trash(path, to);
        // 先记下从哪来、几时删的，再挪文件（规范要的次序：记了没挪成的由回收站自己清）
        const note = fmt.alloc_print(a, $"{info}/{leaf}.trashinfo");
        defer mem.free(a, note);
        const t = time.DateTime.now_local();
        var text = collections.RawList(u8){};
        defer text.deinit(a);
        text.append_slice(a, "[Trash Info]\nPath=");
        const hex = "0123456789ABCDEF";
        for ch in path[0..end] { // 路径照 URL 的规矩转义（规范要的）
            const plain = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9')
                or ch == '/' or ch == '-' or ch == '_' or ch == '.' or ch == '~';
            if (plain) {
                text.push(a, ch);
            } else {
                text.append_slice(a, &.{ '%', hex[ch >> 4], hex[ch & 15] });
            }
        }
        const stamp = fmt.alloc_print(
            a, $"\nDeletionDate={t.year:04}-{t.month:02}-{t.day:02}T{t.hour:02}:{t.minute:02}:{t.second:02}\n"
        );
        defer mem.free(a, stamp);
        text.append_slice(a, stamp);
        write_file(fs, note, text.items) catch return error.unsupported;
        moved_to_trash(path[0..end], to) catch |e| {
            os_delete_path(note) catch {};
            return e;
        };
        return;
    }
    return error.unsupported;
}

// 回收站的文件夹（新分配的）：Linux 是 Trash（里面有 files、info），macOS 是 ~/.Trash；没有家目录是 null
fn trash_folder(a: mem.Allocator, mac: bool) !?[]u8 {
    if (!mac) {
        if (try process.env_var(a, "XDG_DATA_HOME")) |xdg| {
            defer mem.free(a, xdg);
            if (xdg.len != 0) return fmt.alloc_print(a, $"{xdg}/Trash");
        }
    }
    const home = (try process.env_var(a, "HOME")) ?? return null;
    defer mem.free(a, home);
    if (home.len == 0) return null;
    return if (mac) fmt.alloc_print(a, $"{home}/.Trash") else fmt.alloc_print(a, $"{home}/.local/share/Trash");
}

// 挪进去；挪不了的（不在同一个盘：rename 不跨盘，这里不拷）算做不到，别的错照旧报
fn moved_to_trash(from: []const u8, to: []const u8) !void {
    os_rename_path(from, to) catch |e| {
        return if (e == error.not_found or e == error.access_denied) e else error.unsupported;
    };
}

// ---------------------------------------------------------------- 临时文件夹

// 一个新的、只给这次用的临时文件夹：系统的临时目录（process.temp_dir）下的 <prefix>-<16 位随机的十六进制>。
// 测试写文件用：几个测试程序同时跑（CI 的工作树和主目录同时测）也撞不上同一个文件夹（同 Go 的 os.MkdirTemp、Rust 的 tempfile::TempDir；
// 2026-12-14 以前各个测试写固定的名字）。deinit 连里面的一起删掉；path 的分隔符是 /（放进 JSON、URI 不用再转）
//
//     var tmp = try io.TempDir.create(a, "lsp-test");
//     defer tmp.deinit();
//     const path = tmp.file(al, "main.bsl");
@also_called(
    "tempdir", "TemporaryDirectory", "temporary_directory", "mkdtemp", "make_temp_dir", "create_temp_dir", "tmpdir"
)
pub const TempDir = struct {
    a: mem.Allocator,
    path: []u8,

    pub fn create(a: mem.Allocator, prefix: []const u8) !TempDir {
        const base = process.temp_dir(a) catch return error.out_of_memory;
        defer mem.free(a, base);
        var bytes: [8]u8 = undefined;
        sys.random_bytes(&bytes);
        var tag: u64 = 0;
        for b in bytes { tag = (tag << 8) | b; }
        const path = fmt.alloc_print(a, $"{base}/{prefix}-{tag:016x}");
        errdefer mem.free(a, path);
        for *ch in path {
            if (ch.* == '\\') ch.* = '/';
        }
        try make_dir_path(path);
        return .{ .a, .path };
    }

    pub fn deinit(self: *TempDir) void {
        var blk = blocking();
        blk.delete_tree(self.a, self.path) catch {};
        mem.free(self.a, self.path);
    }

    // 里面叫 name 的那个的路径（从 a 分配）
    pub fn file(self: *const TempDir, a: mem.Allocator, name: []const u8) []u8 {
        return fmt.alloc_print(a, $"{self.path}/{name}");
    }
};

pub fn make_dir_path(path: []const u8) !void {
    errdefer about(path);
    return os_make_dir_path(path);
}

// 文件监视（watch.bsl）的句柄：Windows 是目录（overlapped：事件版接完成端口），Linux 是 inotify 的 fd
pub fn watch_open_path(path: []const u8) !i64 {
    return os_watch_open_path(here_if_empty(path));
}

// Linux：给 inotify 加一个目录的监视（新建、删除、改名、修改、目录自己被删），返回监视号
pub fn watch_add_path(fd: i64, path: []const u8) !i32 {
    return os_watch_add_path(fd, here_if_empty(path));
}

// 阻塞地读一批原始的变化；0：系统的缓冲满了（Windows）
pub fn watch_read_sync(h: i64, buf: []u8, recursive: bool, within: ?time.Duration = null) !usize {
    return os_watch_read_sync(h, buf, recursive, within);
}

// Windows 要收的变化：文件名、目录名、大小、最后写的时间、新建
pub const watch_filter: u32 = 0x1 | 0x2 | 0x8 | 0x10 | 0x40;

pub fn real_path_of(a: mem.Allocator, path: []const u8) ![]u8 {
    return os_real_path(a, path);
}

pub fn read_dir_path(a: mem.Allocator, path: []const u8) ![]DirEntry {
    errdefer about(path);
    return os_read_dir_path(a, here_if_empty(path));
}

// 空的是当前目录：path.parent("jobs.jsonc") 给的就是空的。只有读文件夹的这么认，删的不认（delete_tree）
// 2026-12-30：Windows 上原来拼成了 \*，列的是整个盘的根目录
fn here_if_empty(path: []const u8) []const u8 { return if (path.len == 0) "." else path; }

// ---------------------------------------------------------------- 错误

// C 的 errno（POSIX 那份的系统调用失败以后读；Windows 上不调）
pub fn errno() i32 {
    return posix.errno();
}

import std.core.testing;

test "按位置读写、整个读、改长度、落盘；不动顺序读写的位置" {
    const a = testing.allocator();
    const fs = blocking();
    var dir = try TempDir.create(a, "at");
    defer dir.deinit();
    const path = dir.file(a, "log");
    defer mem.free(a, path);
    const f = try File.open(fs, path, .{ .write = true, .create = true });
    defer f.close(fs);
    try f.write_all(fs, "hello world");
    try f.write_at(fs, "W", 6);
    try f.write_all(fs, "!"); // 接着顺序的位置（Windows 的系统接口会挪它，做完放了回去）
    try f.sync(fs);
    try #expect(try f.len(fs) == 12);
    var buf: [5]u8 = undefined;
    try #expect(buf[0..try f.read_at(fs, &buf, 6)] == "World");
    try #expect(try f.read_at(fs, &buf, 100) == 0);
    try f.set_len(fs, 5);
    try f.set_len(fs, 7);
    const g = try File.open(fs, path, .{});
    defer g.close(fs);
    const all = try g.read_all(fs, a);
    defer mem.free(a, all);
    try #expect(all == "hello\0\0");
    // 追加打开的也能截短（日志最后一行写到一半断了电），截完接着写在新的末尾
    const h = try File.open(fs, path, .{ .read = false, .write = true, .append = true });
    defer h.close(fs);
    try h.write_all(fs, "tail");
    try h.set_len(fs, 4);
    try h.write_all(fs, "!");
    try #expect(try g.read_at(fs, &buf, 0) == 5 and buf == "hell!");
    const rest = try g.read_all_from(fs, a, 2); // 跟着日志往下读的那样
    defer mem.free(a, rest);
    try #expect(rest.starts_with("ll!"));
    const none = try g.read_all_from(fs, a, 1000); // 过了末尾：空的
    defer mem.free(a, none);
    try #expect(none.len == 0);
}

test "只按位置读写的（positional）：几个线程同时读写各自的一段，读过了末尾是 0；顺序的读写不给用" {
    const a = testing.allocator();
    const io = blocking();
    var tmp = try TempDir.create(a, "basalt-positional");
    defer tmp.deinit();
    const path = tmp.file(a, "blocks");
    defer mem.free(a, path);
    const f = try io.open(path, .{ .write = true, .create = true, .positional = true });
    defer io.close(f);
    const Worker = struct {
        fn run(file: File, id: u8) !usize {
            var block: [4096]u8 = undefined;
            var good: usize = 0;
            for round in [0 as u64 .. 50) {
                const at = (round * 8 + id) * block.len;
                block[0..].fill(id + round as u8);
                try file.write_at(blocking(), &block, at);
                block[0..].fill(0);
                try file.read_exact_at(blocking(), &block, at);
                if (block[0] == id + round as u8 and block[block.len - 1] == block[0]) good += 1;
            }
            return good;
        }
    };
    var ts: [8]thread.Thread(!usize) = undefined;
    for *t, i in &ts, [0 as u8 ..) { t.* = try thread.spawn(a, .{}, Worker.run, .{ f, i }); }
    var good: usize = 0;
    for *t in &ts { good += try t.join(); }
    try #expect(good == 400 and try f.len(io) == 400 * 4096);
    var rest: [16]u8 = undefined;
    try #expect(try f.read_at(io, &rest, 400 * 4096) == 0 and try f.read_at(io, &rest, 400 * 4096 - 3) == 3);
    try #expect_error(error.unsupported, f.read(io, &rest));
    try #expect_error(error.unsupported, f.write_all(io, "x"));
}

test "make_path 补上缺的几层，重着写的、末尾的分隔符不碍事；是文件的报 not_dir；walk_files 连大小、时间一起给" {
    const a = testing.allocator();
    const blk = blocking();
    var tmp = try TempDir.create(a, "make-path");
    defer tmp.deinit();
    var buf: [512]u8 = undefined;
    const at = tmp.path.len;
    mem.copy(&buf, tmp.path);
    const join: Fn([]const u8) []const u8 = |rest| => {
        mem.copy(buf[at..], rest);
        return buf[0 .. at + rest.len];
    };
    try blk.make_path(join("/x//y/z/"));
    try blk.make_path(join("/x/y/z"));
    try blk.make_path(join("/x/y/w/v"));
    try #expect(is_dir(blk, join("/x/y/z")) and is_dir(blk, join("/x/y/w/v")));
    try write_file(blk, join("/x/two.txt"), "two");
    try write_file(blk, join("/x/y/one.txt"), "1");
    try #expect_error(error.not_dir, blk.make_path(join("/x/two.txt")));
    if (blk.make_path(join("/x/two.txt/deeper"))) |_| return error.no_error else |_| {}
    const files = try walk_files(blk, a, tmp.path, |e| => e.name == "w");
    defer free_files(a, files);
    try #expect(files.len == 2 and files[0].path == "x/two.txt" and files[1].path == "x/y/one.txt");
    const st = try blk.stat(join("/x/two.txt"));
    try #expect(files[0].size == 3 and files[1].size == 1 and files[0].modified_ns == st.modified_ns);
}

test "copy_file：拷大的一段段来，目标有了就换掉；没有的报 not_found" {
    const a = testing.allocator();
    const fs = blocking();
    var dir = try TempDir.create(a, "copy");
    defer dir.deinit();
    const from = dir.file(a, "a");
    defer mem.free(a, from);
    const to = dir.file(a, "b");
    defer mem.free(a, to);
    const big = mem.alloc(a, u8, 200_000); // 比一次拷的多
    defer mem.free(a, big);
    for *b, i in big, [0..) { b.* = #trunc(u8, i *% 31); }
    try write_file(fs, from, big);
    try write_file(fs, to, "old");
    try copy_file(fs, from, to);
    const back = try read_file(fs, a, to);
    defer mem.free(a, back);
    try #expect(back == big);
    try #expect_error(error.not_found, copy_file(fs, "no such file", from));
}

test "回收站：没有的文件报 not_found，相对路径报 invalid_path（都不碰回收站）" {
    const a = testing.allocator();
    var tmp = try TempDir.create(a, "basalt-trash-none");
    defer tmp.deinit();
    const gone = fmt.alloc_print(a, $"{tmp.path}/nothing-here.txt");
    defer mem.free(a, gone);
    if (trash_path(a, gone)) |_| try #expect(false) else |e| try #expect(e == error.not_found);
    if (trash_path(a, "relative.txt")) |_| try #expect(false) else |e| try #expect(e == error.invalid_path);
}

test "回收站（Linux、macOS）：文件挪进回收站的文件夹，Linux 在 info 里记着从哪来（路径转义过）；同名的加序号" {
    if (builtin.os == .windows) return;
    const a = testing.allocator();
    var tmp = try TempDir.create(a, "basalt-trash");
    defer tmp.deinit();
    const fs = blocking();
    // 回收站指到临时文件夹里：不动用户自己的
    const old_data = try process.env_var(a, "XDG_DATA_HOME");
    defer if (old_data) |x| mem.free(a, x);
    const old_home = try process.env_var(a, "HOME");
    defer if (old_home) |x| mem.free(a, x);
    const data = fmt.alloc_print(a, $"{tmp.path}/data");
    defer mem.free(a, data);
    try process.set_env("XDG_DATA_HOME", data);
    try process.set_env("HOME", tmp.path);
    defer process.set_env("XDG_DATA_HOME", old_data) catch {};
    defer process.set_env("HOME", old_home) catch {};
    const mac = builtin.os == .macos;
    const files = if (mac) fmt.alloc_print(a, $"{tmp.path}/.Trash") else fmt.alloc_print(a, $"{data}/Trash/files");
    defer mem.free(a, files);
    const one = fmt.alloc_print(a, $"{tmp.path}/my note.txt");
    defer mem.free(a, one);
    for round in [0..2) {
        try write_file(fs, one, "hi");
        try trash_path(a, one);
        try #expect(!exists(fs, one));
        const there = if (round == 0) fmt.alloc_print(a, $"{files}/my note.txt")
            else fmt.alloc_print(a, $"{files}/my note.txt 2");
        defer mem.free(a, there);
        try #expect(is_file(fs, there));
    }
    if (!mac) {
        const note = fmt.alloc_print(a, $"{data}/Trash/info/my note.txt.trashinfo");
        defer mem.free(a, note);
        const text = try read_file(fs, a, note);
        defer mem.free(a, text);
        try #expect(text.starts_with("[Trash Info]\nPath=/") and text.contains("my%20note.txt\nDeletionDate=20"));
    }
    // 文件夹也行
    const dir = fmt.alloc_print(a, $"{tmp.path}/old");
    defer mem.free(a, dir);
    try fs.make_dir(dir);
    try trash_path(a, dir);
    try #expect(!exists(fs, dir));
}

@tag(.slow) // 真的往系统的回收站里放一个小文件：平时不跑（--slow 才跑）
test "回收站（Windows）：文件进了系统的回收站，原处没有了" {
    if (builtin.os != .windows) return;
    const a = testing.allocator();
    var tmp = try TempDir.create(a, "basalt-trash-win");
    defer tmp.deinit();
    const fs = blocking();
    const one = fmt.alloc_print(a, $"{tmp.path}/basalt-trash-test.txt");
    defer mem.free(a, one);
    try write_file(fs, one, "from the basalt std test");
    try trash_path(a, one);
    try #expect(!exists(fs, one));
}

test "glob：* 不跨文件夹、**/ 任意几层，给的路径能直接打开；点开头的要写明，没有的文件夹是空的" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try TempDir.create(a, "glob");
    defer tmp.deinit();
    for f in [_][]const u8{
        "a.md", "b.txt", "posts/c.md", "posts/2026/d.md", "posts/2026/e.png", ".hid/f.md", "posts/.g.md"
    } {
        const at = fmt.alloc_print(a, $"{tmp.path}/{f}");
        try blocking().make_path(at[0..at.last_index_of("/").!]);
        try write_file(blocking(), at, f);
    }
    const Case = struct { pattern: []const u8, want: []const u8 };
    const cases = [_]Case{
        .{ .pattern = "*.md", .want = "a.md" },
        .{ .pattern = "*/*.md", .want = "posts/c.md" },
        .{ .pattern = "**/*.md", .want = "a.md posts/2026/d.md posts/c.md" },
        .{ .pattern = "posts/**", .want = "posts/2026/d.md posts/2026/e.png posts/c.md" },
        .{ .pattern = "posts/2026/[de].*", .want = "posts/2026/d.md posts/2026/e.png" },
        .{ .pattern = ".hid/*", .want = ".hid/f.md" },
        .{ .pattern = "posts/.*.md", .want = "posts/.g.md" },
        .{ .pattern = "a.md", .want = "a.md" },
        .{ .pattern = "nowhere/*.md", .want = "" },
    };
    for c in cases {
        const found = try glob(blocking(), a, fmt.alloc_print(a, $"{tmp.path}/{c.pattern}"));
        for *f in found { // 带着前面写死的那段，能直接打开
            const text = try read_file(blocking(), a, f.*);
            try #expect(f.*.ends_with(text));
            f.* = text;
        }
        const got = (found as []const []const u8).join(a, " ");
        try #expect(got == c.want);
    }
}

// 写了一半就走
test fn leave_half(fs: Io, to: []const u8) !void {
    var out = try AtomicFile.create(fs, testing.allocator(), to);
    defer out.deinit();
    try out.write("half");
    var buf: [8]u8 = undefined;
    const f = try fs.open(to);
    defer f.close(fs);
    try #expect(buf[0..try f.read(fs, &buf)] == "old");
}

test "AtomicFile：commit 以前别人看到的是旧的，没 commit 就放掉的不留临时文件" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const fs = blocking();
    var tmp = try TempDir.create(testing.allocator(), "basalt-atomic-file");
    defer tmp.deinit();
    const to = tmp.file(a, "x.txt");
    try write_file(fs, to, "old");
    try leave_half(fs, to);
    try #expect((try read_file(fs, a, to)) == "old" and (try fs.read_dir(a, tmp.path)).len == 1);
    var whole = try AtomicFile.create(fs, testing.allocator(), to, .{ .durable = true });
    defer whole.deinit();
    try whole.writer().print($"new {1 + 1}");
    try whole.commit();
    try #expect((try read_file(fs, a, to)) == "new 2" and (try fs.read_dir(a, tmp.path)).len == 1);
    try fs.sync_dir(tmp.path);
    try #expect_error(error.not_found, fs.sync_dir(tmp.file(a, "nowhere")));
}

test "Stat.modified：带小数秒，1970 年以前的也对" {
    const s = Stat{ .size = 0, .is_dir = false, .modified_ns = 1_798_732_800_123_456_789 };
    try #expect(s.modified().nanos == 123_456_789 and s.modified().to_unix() == 1_798_732_800);
    const old = Stat{ .size = 0, .is_dir = false, .modified_ns = -1 };
    try #expect(old.modified().nanos == 999_999_999
        and old.modified().to_unix() == -1
        and old.modified() < s.modified());
}

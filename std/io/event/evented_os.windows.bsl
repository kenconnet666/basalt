//*
事件版的后端：Windows 的 IOCP（evented.bsl 的核心经这些 ev_ 开头的函数用；别的系统的在 evented_os.posix.bsl，接口一样）。
文件按 FILE_FLAG_OVERLAPPED 打开、接到完成端口上，这样的句柄没有文件位置，顺序读写的位置记在这里；循环建的套接字也接上，
AcceptEx / ConnectEx 经 WSAIoctl 拿；本地套接字的连接（ConnectEx 不支持 AF_UNIX）、不支持 AcceptEx 时的本地 accept 交给常驻线程，
做完再接上完成端口；等子进程登记线程池的等待，进程结束时回调把操作投进完成端口。别的线程叫醒循环：投一个 key 是 wake_key 的完成包
*//

import std.core.mem;
import std.sys.win32;
import ..fs.{File, LockReq, OpenOptions, RecvReq, SendToReq, WatchReq, no_offset, watch_filter};
import ..net.{Address, Datagram, SockAddr, Socket};
import ..process.{Child};
import ..fs.{close_file, open_file, watch_open_path};
import ..net.{
    bind_sock, close_sock, net_error_code, new_local_socket, new_socket, set_nodelay, sockaddr_address, to_sockaddr
};
import ..net.sock.{sock_getsockname};
import ..win32.{Place, place_gone, place_moved, place_of, place_put, plain_file};

pub const Backend = struct {
    a: mem.Allocator,
    port: ?*anyopaque, // 完成端口
    accept_ex: usize, // AcceptEx / ConnectEx 的地址（第一次用时经 WSAIoctl 拿）
    connect_ex: usize,
    alarm: Alarm = .{},
    entries: [64]OverlappedEntry, // 上次等到的完成包，ev_next 一个个交回去
    count: u32,
    at: u32,
};

// 准时的闹钟：GetQueuedCompletionStatusEx 的限时按系统的节拍走（15.6 毫秒一格），睡 1 毫秒真要等十几毫秒。高精度的定时器
// 经“等待完成包”挂到完成端口上，响了就来一个 key 是 alarm_key 的包，和别的完成一起等（同 Go 1.23 的 netpollQueueTimer）
const Alarm = struct {
    timer: ?*anyopaque = null,
    packet: ?*anyopaque = null,
    tried: bool = false, // 找过了：老系统没有，就照旧按毫秒等
    set: bool = false, // 挂着：还没响，或者响了的包还没收

    // ns 以后响；没挂上是 false（照旧按毫秒等）
    fn arm(self: *Alarm, port: ?*anyopaque, ns: u64) bool {
        if (!self.tried) {
            self.tried = true;
            self.open();
        }
        const t = self.timer ?? return false;
        const p = self.packet ?? return false;
        // 上次的还没响就被别的叫醒了：先撤下来，已经排进去的包也拿走。正好在响（STATUS_PENDING）的撤不掉，这一次不用它
        if (self.set and cancel_packet.!(p, 1) == 0x103) return false;
        self.set = false;
        if (!win32.set_timer(t, ns)) return false;
        var rang: u8 = 0; // 已经响了的也照样投一个包
        self.set = associate_packet.!(p, port, t, alarm_key, null, 0, 0, &rang) >= 0;
        return self.set;
    }

    fn open(self: *Alarm) void {
        const create = #bit_cast(
            CreatePacket, win32.system_proc("ntdll.dll", "NtCreateWaitCompletionPacket") ?? return
        );
        associate_packet = #bit_cast(
            AssociatePacket, win32.system_proc("ntdll.dll", "NtAssociateWaitCompletionPacket") ?? return
        );
        cancel_packet = #bit_cast(
            CancelPacket, win32.system_proc("ntdll.dll", "NtCancelWaitCompletionPacket") ?? return
        );
        const t = win32.precise_timer() ?? return;
        var p: ?*anyopaque = null;
        if (create(&p, 0x10000000, null) < 0) { // GENERIC_ALL
            _ = CloseHandle(t);
            return;
        }
        self.timer = t;
        self.packet = p;
    }

    fn deinit(self: *Alarm) void {
        if (self.packet) |p| _ = CloseHandle(p);
        if (self.timer) |t| _ = CloseHandle(t);
        self.* = .{};
    }
};

// 只有 ntdll 里有的（Windows 8 起），按名字找。几个循环各在各的线程上第一次用时都会写：写的是一样的地址
const CreatePacket = *fn (*?*anyopaque, u32, ?*anyopaque) i32;
const AssociatePacket = *fn (?*anyopaque, ?*anyopaque, ?*anyopaque, usize, ?*anyopaque, i32, usize, ?*u8) i32;
const CancelPacket = *fn (?*anyopaque, u8) i32;
var associate_packet: ?AssociatePacket = null;
var cancel_packet: ?CancelPacket = null;

const alarm_within: u64 = 100_000_000; // 这么近的才上闹钟（纳秒）

// 每个操作在 EvOp 里放的（EvOp.os，在 EvOp 的最前面）：OVERLAPPED 打头——完成包里的 OVERLAPPED 指针就是 EvOp 的地址
pub const OsOp = struct {
    ov: WinOverlapped,
    status: u32, // 完成包的状态、字节数
    bytes: u32,
    handle: usize, // 取消用：发起操作的句柄
    v6: bool, // accept：监听的套接字是不是 IPv6
    born: u32, // 发起的时候，那个句柄是第几个
    port: ?*anyopaque, // 等子进程时线程池的回调往这投完成包
};

// 各操作放在 EvOp.scratch 里的
const SockScratch = struct { wb: WsaBuf, flags: u32 }; // WSARecv / WSASend
const UdpScratch = struct { wb: WsaBuf, flags: u32, from_len: i32, from: [28]u8, sa: SockAddr };

pub fn ev_init(a: mem.Allocator) !Backend {
    const port = CreateIoCompletionPort(
        #ptr_from_int(*anyopaque, 0xFFFFFFFFFFFFFFFF), null, 0, 1
    ) ?? return error.system_resources;
    return .{
        .a,
        .port,
        .accept_ex = 0,
        .connect_ex = 0,
        .entries = undefined,
        .count = 0,
        .at = 0
    };
}

pub fn ev_deinit(b: *Backend) void {
    b.alarm.deinit();
    _ = CloseHandle(b.port);
}

// 别的线程叫醒循环用的：完成端口一直在，不用另备
pub fn ev_arm(b: *Backend) bool {
    _ = b;
    return true;
}

pub fn ev_armed(b: *const Backend) bool {
    _ = b;
    return true;
}

pub fn ev_notify(b: *Backend) void {
    _ = PostQueuedCompletionStatus(b.port, 0, wake_key, null);
}

// 等完成包（最多 timeout 纳秒，空是一直等），一次最多收 64 个。还早的先粗粗地等到差一点，回去再算一次，快到点了才上闹钟：
// 到点了是空手回去的，循环本来就照现在几点重新看谁该醒
pub fn ev_wait(b: *Backend, timeout: ?u64) void {
    b.count = 0;
    b.at = 0;
    var ms: u32 = 0xFFFFFFFF; // INFINITE
    if (timeout != null and timeout != 0) {
        if (timeout >= alarm_within) ms = #min((timeout - alarm_within / 2) / 1000000, 0xFFFFFFFE) as u32
        else if (!b.alarm.arm(b.port, timeout)) ms = ((timeout + 999999) / 1000000) as u32;
    } else if (timeout != null) {
        ms = 0;
    }
    var n: u32 = 0;
    if (GetQueuedCompletionStatusEx(b.port, &b.entries, 64, &n, ms, 0) == 0) {
        if (GetLastError() == 258) return; // WAIT_TIMEOUT
        #panic("io.Evented: GetQueuedCompletionStatusEx failed");
    }
    b.count = n;
}

pub fn ev_next(b: *Backend) ?Completion {
    if (b.at >= b.count) return null;
    const entry = b.entries[b.at];
    b.at += 1;
    if (entry.key == alarm_key) {
        b.alarm.set = false; // 响过的自己就撤下来了
        return ev_next(b);
    }
    if (entry.key == wake_key) return .notified;
    const e = entry.overlapped.! as *EvOp;
    e.os.status = entry.internal as u32;
    e.os.bytes = entry.bytes;
    return .{ .op = e };
}

pub fn ev_cancel(b: *Backend, e: *EvOp) void {
    _ = b;
    _ = CancelIoEx(#ptr_from_int(*anyopaque, e.os.handle), &e.os.ov);
}

// ---------------------------------------------------------------- 句柄：接到完成端口上

pub fn ev_open(b: *Backend, path: []const u8, opts: OpenOptions) !File {
    const f = try open_file(path, opts, true);
    const h = #ptr_from_int(*anyopaque, f.handle as usize);
    if (CreateIoCompletionPort(h, b.port, 0, 0) == null) {
        _ = CloseHandle(h);
        return error.access_denied;
    }
    _ = place_put(f.handle, .{ .port = #int_from_ptr(b.port), .append = opts.append });
    return f;
}

pub fn ev_forget(b: *Backend, h: i64) void {
    _ = b;
    place_gone(h);
}

pub fn ev_owns_file(b: *const Backend, h: i64) bool {
    return (place_of(h) ?? return false).port == #int_from_ptr(b.port);
}

pub fn ev_adopt_socket(b: *Backend, s: Socket, v6: bool) !void {
    if (CreateIoCompletionPort(#ptr_from_int(*anyopaque, s.handle as usize), b.port, 0, 0) == null)
        return error.system_resources;
    _ = place_put(s.handle, .{ .port = #int_from_ptr(b.port), .v6 });
}

pub fn ev_forget_socket(b: *Backend, h: i64) void {
    _ = b;
    place_gone(h);
}

// 这个套接字的完成包到不到这个循环来。别处建的（io.blocking() 监听好了交进来的）第一次用时接上：以前就地阻塞着做，
// 一个 accept 就把整个循环停住（2026-12-30 写对话的样例撞到的）。它可能在别处关掉、号又给了新的套接字，所以每次都接一下：
// 接成了是头一次见的，说已经接过了的看是不是我们接的；接在别的循环上的不是
fn ours(b: *Backend, e: *EvOp, s: Socket) bool {
    const known = own_place(b, s.handle);
    if (known) |x| {
        e.os.born = x.born;
        if (!x.guest) return true;
    }
    if (CreateIoCompletionPort(#ptr_from_int(*anyopaque, s.handle as usize), b.port, 0, 0) == null)
        return known != null;
    var at = #zero([28]u8);
    const here = if (sock_getsockname(s, &at) == 0) sockaddr_address(&at) else null;
    e.os.born = place_put(s.handle, .{
        .port = #int_from_ptr(b.port),
        .v6 = if (here) |x| x.v6 else false,
        .guest = true
    });
    return true;
}

// 等的时候这头被关掉了（号可能已经给了新开的）
fn shut(e: *const EvOp, s: Socket) bool { return (place_of(s.handle) ?? return true).born != e.os.born; }

// 循环建的套接字不要了（没接上、连不上）
fn drop_socket(b: *Backend, s: Socket) void {
    ev_forget_socket(b, s.handle);
    close_sock(s);
}

// overlapped 地打开目录、接完成端口
pub fn ev_watch_open(b: *Backend, path: []const u8) !i64 {
    const h = try watch_open_path(path);
    if (CreateIoCompletionPort(#ptr_from_int(*anyopaque, h as usize), b.port, 0, 0) == null) {
        _ = CloseHandle(#ptr_from_int(*anyopaque, h as usize));
        return error.access_denied;
    }
    return h;
}

// 起一个进程慢到不该占着循环的线程
pub const ev_slow_spawn = true;

// 刚起好的子进程：父进程这头的管道是 overlapped 的，接到完成端口、记进文件表（像循环打开的文件一样读写）
// 要接给子进程的文件：循环打开的没有自己的位置（overlapped），另开一个普通的给它，从这边读到、写到的地方接着
pub fn ev_lend(b: *Backend, f: File, input: bool) !?File {
    _ = b;
    const at = place_of(f.handle) ?? return null;
    if (GetFileType(f.handle as usize) != 1) return null; // 别的子进程的管道（FILE_TYPE_DISK 才有位置）：直接给
    const access: u32 = if (input) 0x80000000 else if (at.append) 0x0004 else 0x40000000; // GENERIC_READ / FILE_APPEND_DATA / GENERIC_WRITE
    return plain_file(f, access, at.pos) ?? return error.access_denied;
}

pub fn ev_adopt_child(b: *Backend, c: *Child) !void {
    const ends = [3]?File{ c.stdin, c.stdout, c.stderr };
    for end in ends {
        const f = end ?? continue;
        const h = #ptr_from_int(*anyopaque, f.handle as usize);
        var ok = CreateIoCompletionPort(h, b.port, 0, 0) != null;
        if (ok) {
            _ = place_put(f.handle, .{ .port = #int_from_ptr(b.port) });
        }
        if (!ok) { // 接不上：收拾掉这个子进程
            for x in ends {
                if (x) |y| {
                    ev_forget(b, y.handle);
                    close_file(y);
                }
            }
            return error.system_resources;
        }
    }
}

// 常驻线程做完的（结果已经在 op.res 里）：本地套接字连上的、accept 到的接到完成端口上
pub fn ev_after_pool(b: *Backend, e: *EvOp) void {
    switch (e.op.req) {
        .local_connect, .local_accept => {
            const s = e.op.res.sock catch return;
            ev_adopt_socket(b, s, false) catch |err| {
                close_sock(s);
                e.op.res = .{ .sock = err };
            };
        },
        else => {},
    }
}

// ---------------------------------------------------------------- 等的操作

// 接在这个循环的完成端口上的；别的循环打开的，做完了通知到不了这边，照阻塞的做（fs_os.windows.bsl 认得它）
fn own_place(b: *const Backend, h: i64) ?Place {
    const at = place_of(h) ?? return null;
    return if (at.port == #int_from_ptr(b.port)) at else null;
}

// 文件的读写：overlapped 的 ReadFile / WriteFile 交给完成端口（同步做完的也照样有完成包），顺序读写的位置记在这里；
// 不是循环打开的文件就地做；管道、控制台（标准输入）不知道要等多久，交给常驻线程
pub fn ev_start_rw(b: *Backend, e: *EvOp, f: File, addr: usize, len: usize, offset: u64, is_write: bool) Start {
    const at = own_place(b, f.handle)
        ?? return if (offset != no_offset or GetFileType(f.handle as usize) == 1) .here else .pool; // FILE_TYPE_DISK
    const off = if (offset != no_offset) offset
        else if (is_write and at.append) 0xFFFFFFFFFFFFFFFF // 两半都是 0xFFFFFFFF：接在末尾
        else at.pos;
    e.os.born = at.born;
    e.os.ov = zero_ov(off);
    e.os.handle = f.handle as usize;
    const h = #ptr_from_int(*anyopaque, f.handle as usize);
    const n = #min(len, 0x40000000) as u32;
    const ok = if (is_write) WriteFileEx(h, addr, n, null, &e.os.ov) else ReadFileEx(h, addr, n, null, &e.os.ov);
    if (ok == 0) {
        const err = GetLastError();
        if (err != 997) { // ERROR_IO_PENDING
            e.op.res = .{ .n = win_rw_failed(err, is_write) };
            return .done;
        }
    }
    return .pending;
}

pub fn ev_finish_rw(b: *Backend, e: *EvOp, f: File, offset: u64, is_write: bool, canceled: bool) !usize {
    _ = b;
    const status = e.os.status;
    var n: usize = 0;
    if (status == 0) {
        n = e.os.bytes as usize;
    } else if (!canceled and (if (place_of(f.handle)) |x| x.born != e.os.born else true)) {
        return error.closed; // 等的时候这头被关掉了
    } else if (status == 0xC0000120) { // STATUS_CANCELLED
        return error.canceled;
    } else if (status == 0xC0000011 or (status == 0xC000014B and !is_write)) { // STATUS_END_OF_FILE、STATUS_PIPE_BROKEN
        return 0;
    } else if (status == 0xC000007F) { // STATUS_DISK_FULL
        return error.no_space;
    } else if (is_write and (status == 0xC000014B or status == 0xC00000B1)) { // STATUS_PIPE_BROKEN、STATUS_PIPE_CLOSING
        return error.broken_pipe;
    } else {
        return if (is_write) error.write_failed else error.read_failed;
    }
    if (offset == no_offset) {
        place_moved(f.handle, e.os.born, n);
    }
    return n;
}

// 文件监视：overlapped 的 ReadDirectoryChangesW
pub fn ev_start_watch(b: *Backend, e: *EvOp, w: WatchReq) Start {
    _ = b;
    e.os.ov = zero_ov(0);
    e.os.handle = w.h as usize;
    if (ReadDirectoryChangesW(
        #ptr_from_int(*anyopaque, w.h as usize), w.buf.ptr, #min(w.buf.len, 0x10000) as u32, if (w.recursive) 1 else 0,
        watch_filter, null, &e.os.ov, null
    ) == 0) {
        e.op.res = .{ .n = error.read_failed };
        return .done;
    }
    return .pending;
}

pub fn ev_finish_watch(b: *Backend, e: *EvOp, canceled: bool) !usize {
    _ = b;
    _ = canceled;
    if (e.os.status == 0x10C) return 0; // STATUS_NOTIFY_ENUM_DIR：系统的缓冲满了
    if (e.os.status == 0xC0000120) return error.canceled;
    if (e.os.status != 0) return error.read_failed;
    return e.os.bytes as usize;
}

// 等文件锁：LockFileEx 本来就是异步的，轮到了完成端口叫醒，先等的先拿到
pub const ev_waits_for_lock = true;

pub fn ev_start_lock(b: *Backend, e: *EvOp, l: LockReq) Start {
    _ = b;
    e.os.ov = zero_ov(0);
    e.os.handle = l.f.handle as usize;
    const flags: u32 = if (l.kind == .exclusive) 2 else 0; // LOCKFILE_EXCLUSIVE_LOCK
    const h = #ptr_from_int(*anyopaque, e.os.handle);
    if (LockFileEx(h, flags, 0, 0xFFFFFFFF, 0xFFFFFFFF, &e.os.ov) != 0 or GetLastError() == 997) return .pending; // ERROR_IO_PENDING
    e.op.res = .{ .n = error.access_denied };
    return .done;
}

pub fn ev_finish_lock(b: *Backend, e: *EvOp) !usize {
    _ = b;
    if (e.os.status == 0xC0000120) return error.canceled; // STATUS_CANCELLED
    return if (e.os.status == 0) 0 else error.access_denied;
}

// accept：AcceptEx（新的套接字先建好、两个地址放在 scratch 里）；本地的不支持 AcceptEx 时交给常驻线程
pub fn ev_start_accept(b: *Backend, e: *EvOp, l: Socket, local: bool) Start {
    if (!ours(b, e, l)) return .pool;
    const v6 = !local and (if (place_of(l.handle)) |x| x.v6 else false);
    if (b.accept_ex == 0) b.accept_ex = load_ext(l, &wsaid_acceptex);
    if (b.accept_ex == 0) return .pool;
    const s = (if (local) new_local_socket() else new_socket(v6)) catch |err| return failed(e, err);
    e.aux = s.handle as usize;
    e.os.v6 = v6;
    e.os.handle = l.handle as usize;
    e.os.ov = zero_ov(0);
    const addr_len: u32 = if (local) 126 else 44; // 各 sockaddr_un / sockaddr_in6 + 16
    const accept_ex = #ptr_from_int(*fn (u64, u64, usize, u32, u32, u32, ?*u32, *WinOverlapped) i32, b.accept_ex);
    if (accept_ex(
        l.handle as u64, s.handle as u64, #int_from_ptr(&e.scratch), 0, addr_len, addr_len, null, &e.os.ov
    ) == 0) {
        const err = WSAGetLastError();
        if (err != 997) { // WSA_IO_PENDING
            close_sock(s);
            if (local and (err == 10045 or err == 10022)) return .pool; // WSAEOPNOTSUPP / WSAEINVAL
            return failed(e, if (err == 10022) error.closed else net_error_code(err)); // 正被别的线程关着（sock_unlistened）
        }
    }
    return .pending;
}

pub fn ev_finish_accept(b: *Backend, e: *EvOp, l: Socket, local: bool, canceled: bool) !Socket {
    const s = Socket{ .handle = e.aux as i64 };
    errdefer close_sock(s);
    if (e.os.status != 0 and !canceled and shut(e, l)) return error.closed;
    if (e.os.status != 0) return if (e.os.status == 0xC0000120) error.canceled else overlapped_error(l, &e.os.ov); // STATUS_CANCELLED
    var lh: u64 = l.handle as u64;
    _ = win_setsockopt_ev(s.handle as u64, 0xFFFF, 0x700B, &lh, 8); // SOL_SOCKET、SO_UPDATE_ACCEPT_CONTEXT
    if (!local) set_nodelay(s);
    try ev_adopt_socket(b, s, e.os.v6);
    return s;
}

// TCP 的 connect：ConnectEx（要先绑一个地址、接上完成端口），地址放在 scratch 里
pub fn ev_start_connect(b: *Backend, e: *EvOp, addr: Address) Start {
    const s = new_socket(addr.v6) catch |err| return failed(e, err);
    const sa = &e.scratch as *SockAddr;
    sa.* = to_sockaddr(addr);
    e.aux = s.handle as usize;
    bind_sock(s, Address{ .v6 = addr.v6, .ip = #zero([16]u8), .port = 0 }) catch |err| {
        close_sock(s);
        return failed(e, err);
    };
    if (b.connect_ex == 0) b.connect_ex = load_ext(s, &wsaid_connectex);
    if (b.connect_ex == 0) {
        close_sock(s);
        return failed(e, error.net_failed);
    }
    ev_adopt_socket(b, s, addr.v6) catch |err| {
        close_sock(s);
        return failed(e, err);
    };
    e.os.handle = s.handle as usize;
    e.os.ov = zero_ov(0);
    const connect_ex = #ptr_from_int(
        *fn (u64, *const [28]u8, i32, usize, u32, ?*u32, *WinOverlapped) i32, b.connect_ex
    );
    if (connect_ex(s.handle as u64, &sa.bytes, sa.len, 0, 0, null, &e.os.ov) == 0) {
        const err = WSAGetLastError();
        if (err != 997) {
            drop_socket(b, s);
            return failed(e, net_error_code(err));
        }
    }
    return .pending;
}

// 本地的 connect：交给常驻线程（ConnectEx 不支持 AF_UNIX，本地的连接马上有结果），做完再接完成端口（ev_after_pool）
pub fn ev_start_local_connect(b: *Backend, e: *EvOp, path: []const u8) Start {
    _ = b;
    _ = e;
    _ = path;
    return .pool;
}

pub fn ev_finish_connect(b: *Backend, e: *EvOp, tcp: bool, canceled: bool) !Socket {
    _ = canceled;
    const s = Socket{ .handle = e.aux as i64 };
    if (e.os.status != 0) {
        const err = if (e.os.status == 0xC0000120) error.canceled else overlapped_error(s, &e.os.ov);
        drop_socket(b, s);
        return err;
    }
    _ = win_setsockopt_ev(s.handle as u64, 0xFFFF, 0x7010, null, 0); // SO_UPDATE_CONNECT_CONTEXT
    if (tcp) set_nodelay(s);
    return s;
}

// 收发：overlapped 的 WSARecv / WSASend（WsaBuf 和 flags 放在 scratch 里）；接在别的循环上的套接字交给常驻线程
pub fn ev_start_sock(b: *Backend, e: *EvOp, s: Socket, addr: usize, len: usize, is_send: bool) Start {
    if (!ours(b, e, s)) return .pool;
    const sc = &e.scratch as *SockScratch;
    sc.wb = WsaBuf{ .len = #min(len, 0x40000000) as u32, .buf = addr };
    sc.flags = 0;
    e.os.handle = s.handle as usize;
    e.os.ov = zero_ov(0);
    const r = if (is_send) WSASend(s.handle as u64, &sc.wb, 1, null, 0, &e.os.ov, null)
        else WSARecv(s.handle as u64, &sc.wb, 1, null, &sc.flags, &e.os.ov, null);
    if (r != 0) {
        const err = WSAGetLastError();
        if (err != 997) {
            e.op.res = .{ .sent = net_error_code(err) };
            return .done;
        }
    }
    return .pending;
}

// 收发、UDP 发的结果：字节数
pub fn ev_finish_sock(b: *Backend, e: *EvOp, s: Socket, canceled: bool) !usize {
    _ = b;
    if (e.os.status != 0 and !canceled and shut(e, s)) return error.closed;
    // 撤掉的：取消了这个协程，还是别处把连接断了（TcpStream.abort）
    if (e.os.status == 0xC0000120) return if (canceled) error.canceled else error.connection_reset;
    if (e.os.status != 0) return overlapped_error(s, &e.os.ov);
    return e.os.bytes as usize;
}

// UDP 发：overlapped 的 WSASendTo
pub fn ev_start_send_to(b: *Backend, e: *EvOp, r: SendToReq) Start {
    if (!ours(b, e, r.s)) return .pool;
    const u = &e.scratch as *UdpScratch;
    u.sa = to_sockaddr(r.to);
    u.wb = WsaBuf{ .len = #min(r.data.len, 0x40000000) as u32, .buf = #int_from_ptr(r.data.ptr) };
    e.os.handle = r.s.handle as usize;
    e.os.ov = zero_ov(0);
    if (WSASendTo(r.s.handle as u64, &u.wb, 1, null, 0, &u.sa.bytes, u.sa.len, &e.os.ov, null) != 0) {
        const err = WSAGetLastError();
        if (err != 997) {
            e.op.res = .{ .sent = net_error_code(err) };
            return .done;
        }
    }
    return .pending;
}

// UDP 收：overlapped 的 WSARecvFrom（发来的地址写在 scratch 里，等到完成才离开）
pub fn ev_start_recv_from(b: *Backend, e: *EvOp, r: RecvReq) Start {
    if (!ours(b, e, r.s)) return .pool;
    const u = &e.scratch as *UdpScratch;
    u.from = #zero([28]u8);
    u.wb = WsaBuf{ .len = #min(r.buf.len, 0x40000000) as u32, .buf = #int_from_ptr(r.buf.ptr) };
    u.flags = 0;
    u.from_len = 28;
    e.os.handle = r.s.handle as usize;
    e.os.ov = zero_ov(0);
    if (WSARecvFrom(r.s.handle as u64, &u.wb, 1, null, &u.flags, &u.from, &u.from_len, &e.os.ov, null) != 0) {
        const err = WSAGetLastError();
        if (err != 997 and err != 10040) { // WSA_IO_PENDING、WSAEMSGSIZE（完成包照样来）
            e.op.res = .{ .dgram = net_error_code(err) };
            return .done;
        }
    }
    return .pending;
}

pub fn ev_finish_recv_from(b: *Backend, e: *EvOp, s: Socket, canceled: bool) !Datagram {
    _ = b;
    if (e.os.status != 0 and !canceled and shut(e, s)) return error.closed;
    const u = &e.scratch as *UdpScratch;
    const unknown = Address.ip4(0, 0, 0, 0, 0);
    if (e.os.status == 0x80000005)
        return Datagram{ .len = u.wb.len as usize, .from = sockaddr_address(&u.from) ?? unknown }; // STATUS_BUFFER_OVERFLOW：截断了
    if (e.os.status != 0) return if (e.os.status == 0xC0000120) error.canceled else overlapped_error(s, &e.os.ov);
    return Datagram{ .len = e.os.bytes as usize, .from = sockaddr_address(&u.from) ?? unknown };
}

// 等子进程结束（不响应取消）：登记线程池的等待，进程结束时回调把这个操作投进完成端口；登记不了时就地阻塞地等
pub fn ev_start_process_wait(b: *Backend, e: *EvOp, c: *Child) Start {
    e.os.ov = zero_ov(0);
    e.os.port = b.port;
    var wh: ?*anyopaque = null;
    if (RegisterWaitForSingleObject(
        &wh, #ptr_from_int(*anyopaque, c.handle as usize), process_exited, e, 0xFFFFFFFF, 0x8
    ) == 0)
        return .here; // WT_EXECUTEONLYONCE
    e.aux = #int_from_ptr(wh.!);
    return .uncancelable;
}

pub fn ev_finish_process_wait(b: *Backend, e: *EvOp, c: *Child) u32 {
    _ = b;
    _ = UnregisterWaitEx(#ptr_from_int(*anyopaque, e.aux), #ptr_from_int(*anyopaque, 0xFFFFFFFFFFFFFFFF)); // 等回调返回（它已经投过完成包了）
    return c.leave();
}

// ---------------------------------------------------------------- IOCP 的小件

const WinOverlapped = struct { internal: u64, internal_high: u64, offset: u32, offset_high: u32, event: ?*anyopaque };
const OverlappedEntry = struct { key: usize, overlapped: ?*WinOverlapped, internal: usize, bytes: u32 };

// 别的线程叫醒循环的完成包的 key（操作的完成包都是 0）
const wake_key: usize = 1;
const alarm_key: usize = 2;

// 子进程结束时在线程池的线程上跑（C 的约定）：只把等它的操作投进完成端口，别的都在循环的线程上做
fn process_exited(ctx: ?*anyopaque, timed_out: u8) void {
    _ = timed_out;
    const e = ctx.! as *EvOp;
    _ = PostQueuedCompletionStatus(e.os.port, 0, 0, &e.os.ov);
}

fn zero_ov(offset: u64) WinOverlapped {
    return .{
        .internal = 0,
        .internal_high = 0,
        .offset = #trunc(u32, offset),
        .offset_high = #trunc(u32, offset >> 32),
        .event = null
    };
}

// 读写文件没交出去时的错误
fn win_rw_failed(err: u32, is_write: bool) !usize {
    if ((err == 38 or err == 109) and !is_write) return 0; // ERROR_HANDLE_EOF、ERROR_BROKEN_PIPE（管道的另一头关了）
    if (err == 112) return error.no_space; // ERROR_DISK_FULL
    if (is_write and (err == 109 or err == 232)) return error.broken_pipe; // ERROR_BROKEN_PIPE、ERROR_NO_DATA
    return if (is_write) error.write_failed else error.read_failed;
}

// 套接字的 overlapped 操作带着错完成：经 WSAGetOverlappedResult 拿 WSA 的错误号
fn overlapped_error(s: Socket, ov: *WinOverlapped) anyerror {
    var bytes: u32 = 0;
    var flags: u32 = 0;
    if (WSAGetOverlappedResult(s.handle as u64, ov, &bytes, 0, &flags) != 0) return error.net_failed;
    return net_error_code(WSAGetLastError());
}

// AcceptEx / ConnectEx 不在 ws2_32 里直接导出：经 WSAIoctl(SIO_GET_EXTENSION_FUNCTION_POINTER) 拿地址
const Guid = struct { a: u32, b: u16, c: u16, d: [8]u8 };
const wsaid_acceptex = Guid{
    .a = 0xb5367df1,
    .b = 0xcbac,
    .c = 0x11cf,
    .d = .{ 0x95, 0xca, 0x00, 0x80, 0x5f, 0x48, 0xa1, 0x92 }
};
const wsaid_connectex = Guid{
    .a = 0x25a207b9,
    .b = 0xddf3,
    .c = 0x4660,
    .d = .{ 0x8e, 0xe9, 0x76, 0xe5, 0x8c, 0x74, 0x06, 0x3e }
};

fn load_ext(s: Socket, id: *const Guid) usize {
    var out: usize = 0;
    var bytes: u32 = 0;
    if (WSAIoctl(s.handle as u64, 0xC8000006, id, 16, &out, 8, &bytes, null, null) != 0) return 0;
    return out;
}

const WsaBuf = struct { len: u32, buf: usize };

extern fn WSASendTo(
    s: u64, bufs: *WsaBuf, n: u32, bytes: ?*u32, flags: u32, to: *const [28]u8, to_len: i32, ov: *WinOverlapped,
    done: ?*anyopaque
) i32;
extern fn WSARecvFrom(
    s: u64, bufs: *WsaBuf, n: u32, bytes: ?*u32, flags: *u32, from: *[28]u8, from_len: *i32, ov: *WinOverlapped,
    done: ?*anyopaque
) i32;
extern fn WSAIoctl(
    s: u64, code: u32, input: *const Guid, in_len: u32, output: *usize, out_len: u32, bytes: *u32, ov: ?*WinOverlapped,
    done: ?*anyopaque
) i32;
extern fn WSARecv(s: u64, bufs: *WsaBuf, n: u32, bytes: ?*u32, flags: *u32, ov: *WinOverlapped, done: ?*anyopaque) i32;
extern fn WSASend(s: u64, bufs: *WsaBuf, n: u32, bytes: ?*u32, flags: u32, ov: *WinOverlapped, done: ?*anyopaque) i32;
extern fn WSAGetOverlappedResult(s: u64, ov: *WinOverlapped, bytes: *u32, wait: i32, flags: *u32) i32;
extern fn WSAGetLastError() i32;
@link_name("setsockopt") extern fn win_setsockopt_ev(
    s: u64, level: i32, name: i32, val: ?*const anyopaque, len: i32
) i32;
extern fn GetFileType(h: usize) u32;
extern fn CreateIoCompletionPort(h: ?*anyopaque, port: ?*anyopaque, key: usize, threads: u32) ?*anyopaque;
extern fn CancelIoEx(h: ?*anyopaque, ov: ?*WinOverlapped) i32;
extern fn ReadDirectoryChangesW(
    h: ?*anyopaque, buf: [*]u8, len: u32, subtree: i32, filter: u32, got: ?*u32, ov: *WinOverlapped,
    routine: ?*anyopaque
) i32;
extern fn LockFileEx(h: ?*anyopaque, flags: u32, reserved: u32, low: u32, high: u32, ov: *WinOverlapped) i32;
extern fn RegisterWaitForSingleObject(
    wait: *?*anyopaque, h: ?*anyopaque, callback: *fn (?*anyopaque, u8) void, ctx: ?*anyopaque, ms: u32, flags: u32
) i32;
extern fn UnregisterWaitEx(wait: ?*anyopaque, done: ?*anyopaque) i32;
extern fn PostQueuedCompletionStatus(port: ?*anyopaque, bytes: u32, key: usize, ov: ?*WinOverlapped) i32;
extern fn GetQueuedCompletionStatusEx(
    port: ?*anyopaque, entries: [*]OverlappedEntry, n: u32, removed: *u32, ms: u32, alertable: i32
) i32;
extern fn CloseHandle(h: ?*anyopaque) i32;
extern fn GetLastError() u32;
// 同 fs.bsl 的 ReadFile / WriteFile，换了参数类型（OVERLAPPED 是这里的，读到几个不要）
@link_name("ReadFile") extern fn ReadFileEx(h: ?*anyopaque, buf: usize, n: u32, got: ?*u32, ov: *WinOverlapped) i32;
@link_name("WriteFile") extern fn WriteFileEx(h: ?*anyopaque, data: usize, n: u32, put: ?*u32, ov: *WinOverlapped) i32;

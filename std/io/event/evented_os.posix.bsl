//*
事件版的后端：Linux、macOS、安卓（evented.bsl 的核心经这些 ev_ 开头的函数用；Windows 的在 evented_os.windows.bsl，接口一样）。
Linux 上是 io_uring（直接用系统调用，不靠 liburing）——读写提交 IORING_OP_READ / WRITE（顺序读写给偏移 -1 用文件自己的位置），
等待带超时用 IORING_ENTER_EXT_ARG（5.11 以后的内核）；起不来（老内核、容器里禁了、qemu-user）和别的系统（macOS、安卓：安卓 13 起
应用里禁了 io_uring）上，要等的操作都交给常驻线程（就地做会卡住循环：inotify、管道、套接字可能一直等）。
别的线程叫醒循环：写 eventfd（macOS 没有，用管道）；有环时环里一直挂着一个对它的 READ，没有时在它上面 poll。
以后 macOS 的 kqueue 后端做成 evented_os.macos.bsl
*//

import builtin;
import std.core.mem;
import std.sys.posix;

pub const Backend = struct {
    ring: Uring, // fd < 0：没有，都交给常驻线程
    wake_fd: i32, // 叫醒循环的：Linux 是 eventfd（读写同一个）、macOS 是管道的读端（poll 它）
    wake_wr: i32, // 写这头叫醒：Linux 同 wake_fd、macOS 是管道的写端
    wake_buf: u64, // 挂在环里的 READ 读进来的地方（地址在 run 期间不变）
    wake_armed: bool,
    notified: bool, // 没有环时：poll 到 wake_fd 可读了，ev_next 交回一次 .notified
    cq_head: u32, // 有环时：这次等到的完成，ev_next 一个个交回去
    cq_tail: u32,
};

// 每个操作在 EvOp 里放的（EvOp.os）：CQE 的 res
pub const OsOp = struct { res: i32 };

// 各操作放在 EvOp.scratch 里的：UDP 的 msghdr、iovec、对方的地址
const UdpScratch = struct { from: [28]u8, sa: SockAddr, iov: Iovec, msg: MsgHdr };

// io_uring 只有 Linux 有（别的系统上同号的系统调用是别的）：编译期就知道，别的系统上用环的那些分支不生成
const has_uring = builtin.os == .linux;

pub fn ev_init(a: mem.Allocator) !Backend {
    _ = a;
    return .{
        .ring = Uring.init(),
        .wake_fd = -1,
        .wake_wr = -1,
        .wake_buf = 0,
        .wake_armed = false,
        .notified = false,
        .cq_head = 0,
        .cq_tail = 0
    };
}

pub fn ev_deinit(b: *Backend) void {
    b.ring.deinit(); // 挂着的 eventfd 的 READ 跟着环一起没
    if (b.wake_fd >= 0) _ = close(b.wake_fd);
    if (b.wake_wr >= 0 and b.wake_wr != b.wake_fd) _ = close(b.wake_wr);
}

// 备好别的线程叫醒循环用的：建 eventfd（macOS 是管道）；有环时在环里挂上对它的 READ（user_data 是 wake_mark），
// 在 run 以后第一次用时做（要地址不再变的 wake_buf）。建不了时是 false（叫不醒循环：交给常驻线程的就地做）
pub fn ev_arm(b: *Backend) bool {
    if (b.wake_fd < 0) {
        if (posix.darwin) { // macOS 没有 eventfd：管道（写 8 个字节叫醒一次，poll 读端）
            var fds: [2]i32 = .{ -1, -1 };
            if (posix.pipe_cloexec(&fds) != 0) return false;
            b.wake_fd = fds[0];
            b.wake_wr = fds[1];
        } else {
            b.wake_fd = eventfd(0, 0x80000); // EFD_CLOEXEC
            if (b.wake_fd < 0) return false;
            b.wake_wr = b.wake_fd;
        }
    }
    if (!has_uring or b.ring.fd < 0) return true;
    if (!b.wake_armed) {
        b.ring.submit(wake_mark, 22, b.wake_fd, #int_from_ptr(&b.wake_buf), 8, 0, 0); // IORING_OP_READ
        b.wake_armed = true;
    }
    return true;
}

// 叫得醒循环吗（备好过）：别的线程上读，循环跑起来以后就不再变
pub fn ev_armed(b: *const Backend) bool {
    return b.wake_fd >= 0;
}

pub fn ev_notify(b: *Backend) void {
    const one: u64 = 1;
    _ = write(b.wake_wr, &one, 8);
}

// 有环时交上攒着的 SQE、等至少一个完成；没有时在 wake_fd 上 poll（常驻线程做完的、别的线程请叫的都经它叫醒），等到计时器到点为止
pub fn ev_wait(b: *Backend, timeout: ?u64) void {
    if (has_uring and b.ring.fd >= 0) {
        b.ring.enter(timeout);
        b.cq_head = b.ring.word(b.ring.cq_off.head).*;
        b.cq_tail = #atomic_load(b.ring.word(b.ring.cq_off.tail), .acquire);
    } else if (b.wake_fd >= 0) {
        var p = PollFd{ .fd = b.wake_fd, .events = 1, .revents = 0 }; // POLLIN
        const ms: i32 = if (timeout != null) #min((timeout + 999999) / 1000000, 0x7FFFFFFF) as i32 else -1;
        if (poll(&p, 1, ms) > 0 and p.revents & 1 != 0) {
            var count: u64 = 0;
            _ = read(b.wake_fd, &count, 8); // 清掉计数
            b.notified = true;
        }
    } else if (timeout != null) {
        sleep_thread(.{ .ns = timeout });
    }
}

pub fn ev_next(b: *Backend) ?Completion {
    if (has_uring and b.ring.fd >= 0) {
        while (b.cq_head != b.cq_tail) {
            const cqe = b.ring.cqe(b.cq_head).*;
            b.cq_head +%= 1;
            if (cqe.user_data == 0) continue; // 取消请求自己的完成（被取消的那个另有一个）
            if (cqe.user_data == wake_mark) { // 别的线程写了 eventfd：再把 READ 挂上
                b.wake_armed = false;
                _ = ev_arm(b);
                return .notified;
            }
            const e = #ptr_from_int(*EvOp, cqe.user_data as usize);
            e.os.res = cqe.res;
            return .{ .op = e };
        }
        #atomic_store(b.ring.word(b.ring.cq_off.head), b.cq_head, .release); // 都交回去了：CQE 的位置还给内核
        return null;
    }
    if (b.notified) {
        b.notified = false;
        return .notified;
    }
    return null;
}

// 撤掉交给环的（IORING_OP_ASYNC_CANCEL）：它带着 -ECANCELED 完成
pub fn ev_cancel(b: *Backend, e: *EvOp) void {
    b.ring.cancel(#int_from_ptr(e));
}

// ---------------------------------------------------------------- 句柄：照常打开，不用登记

pub fn ev_open(b: *Backend, path: []const u8, opts: OpenOptions) !File {
    _ = b;
    return open_file(path, opts, false);
}

pub fn ev_forget(b: *Backend, h: i64) void {
    _ = b;
    _ = h;
}

pub fn ev_owns_file(b: *const Backend, h: i64) bool {
    _ = b;
    _ = h;
    return false;
}

pub fn ev_adopt_socket(b: *Backend, s: Socket, v6: bool) !void {
    _ = b;
    _ = s;
    _ = v6;
}

pub fn ev_forget_socket(b: *Backend, h: i64) void {
    _ = b;
    _ = h;
}

// inotify 的 fd（Linux；读的时候交给 io_uring）、kqueue 的（macOS，交给常驻线程读）
pub fn ev_watch_open(b: *Backend, path: []const u8) !i64 {
    _ = b;
    return watch_open_path(path);
}

pub fn ev_process_spawn(b: *Backend, cmd: *const Command) !Child {
    _ = b;
    return spawn_child(cmd, false);
}

pub fn ev_after_pool(b: *Backend, e: *EvOp) void {
    _ = b;
    _ = e;
}

// ---------------------------------------------------------------- 等的操作：交给 io_uring，没有环时交给常驻线程

// 有环吗（没有时交给常驻线程）
fn ring_on(b: *const Backend) bool {
    return has_uring and b.ring.fd >= 0;
}

// 带着错完成的：被取消的（-ECANCELED，或者等它的单元取消了）是 canceled
fn canceled_or(e: *const EvOp, canceled: bool) bool {
    return e.os.res == -125 or canceled; // ECANCELED
}

// 文件的读写：io_uring 的 READ / WRITE（no_offset 就是 -1：用文件自己的位置）
pub fn ev_start_rw(b: *Backend, e: *EvOp, f: File, addr: usize, len: usize, offset: u64, is_write: bool) Start {
    if (!ring_on(b)) return .pool;
    b.ring.submit(
        #int_from_ptr(e), if (is_write) 23 else 22, f.handle as i32, addr, #min(len, 0x7FFFF000) as u32, offset, 0
    ); // IORING_OP_WRITE / READ
    return .pending;
}

pub fn ev_finish_rw(b: *Backend, e: *EvOp, f: File, offset: u64, is_write: bool, canceled: bool) !usize {
    _ = b;
    _ = offset;
    if (e.os.res >= 0) return e.os.res as usize;
    if (canceled_or(e, canceled)) return error.canceled;
    if (-e.os.res == 28) return error.no_space; // ENOSPC
    if (!is_write and posix.hung_up(f.handle as i32, -e.os.res)) return 0;
    return if (is_write) error.write_failed else error.read_failed;
}

// 文件监视：读 inotify 的 fd（同文件的读）
pub fn ev_start_watch(b: *Backend, e: *EvOp, w: WatchReq) Start {
    return ev_start_rw(b, e, File{ .handle = w.h }, #int_from_ptr(w.buf.ptr), w.buf.len, no_offset, false);
}

pub fn ev_finish_watch(b: *Backend, e: *EvOp, canceled: bool) !usize {
    return ev_finish_rw(b, e, File{ .handle = -1 }, 0, false, canceled);
}

// accept：io_uring 的 ACCEPT
pub fn ev_start_accept(b: *Backend, e: *EvOp, l: Socket, local: bool) Start {
    _ = local;
    if (!ring_on(b)) return .pool;
    b.ring.submit(#int_from_ptr(e), 13, l.handle as i32, 0, 0, 0, 0x80000); // IORING_OP_ACCEPT，accept_flags = SOCK_CLOEXEC
    return .pending;
}

pub fn ev_finish_accept(b: *Backend, e: *EvOp, l: Socket, local: bool, canceled: bool) !Socket {
    _ = b;
    _ = l;
    if (e.os.res < 0) return if (canceled_or(e, canceled)) error.canceled else net_error_code(-e.os.res);
    const s = Socket{ .handle = e.os.res as i64 };
    if (!local) set_nodelay(s);
    return s;
}

// TCP 的 connect：io_uring 的 CONNECT，地址放在 scratch 里
pub fn ev_start_connect(b: *Backend, e: *EvOp, addr: Address) Start {
    if (!ring_on(b)) return .pool;
    const s = new_socket(addr.v6) catch |err| return failed(e, err);
    const sa = &e.scratch as *SockAddr;
    sa.* = to_sockaddr(addr);
    e.aux = s.handle as usize;
    b.ring.submit(#int_from_ptr(e), 16, s.handle as i32, #int_from_ptr(&sa.bytes), 0, sa.len as u64, 0); // IORING_OP_CONNECT：off 放地址的长度
    return .pending;
}

// 本地的 connect：io_uring 的 CONNECT
pub fn ev_start_local_connect(b: *Backend, e: *EvOp, path: []const u8) Start {
    if (!ring_on(b)) return .pool;
    const u = &e.scratch as *UnixAddr;
    u.* = unix_sockaddr(path) catch |err| return failed(e, err);
    const s = new_local_socket() catch |err| return failed(e, err);
    e.aux = s.handle as usize;
    b.ring.submit(#int_from_ptr(e), 16, s.handle as i32, #int_from_ptr(&u.bytes), 0, u.len as u64, 0); // IORING_OP_CONNECT
    return .pending;
}

pub fn ev_finish_connect(b: *Backend, e: *EvOp, tcp: bool, canceled: bool) !Socket {
    _ = b;
    const s = Socket{ .handle = e.aux as i64 };
    if (e.os.res < 0) {
        close_sock(s);
        return if (canceled_or(e, canceled)) error.canceled else net_error_code(-e.os.res);
    }
    if (tcp) set_nodelay(s);
    return s;
}

// 收发：io_uring 的 RECV / SEND（MSG_NOSIGNAL）
pub fn ev_start_sock(b: *Backend, e: *EvOp, s: Socket, addr: usize, len: usize, is_send: bool) Start {
    if (!ring_on(b)) return .pool;
    b.ring.submit(
        #int_from_ptr(e), if (is_send) 26 else 27, s.handle as i32, addr, #min(len, 0x7FFFF000) as u32, 0,
        if (is_send) 0x4000 else 0
    ); // IORING_OP_SEND / RECV
    return .pending;
}

pub fn ev_finish_sock(b: *Backend, e: *EvOp, s: Socket, canceled: bool) !usize {
    _ = b;
    _ = s;
    if (e.os.res < 0) return if (canceled_or(e, canceled)) error.canceled else net_error_code(-e.os.res);
    return e.os.res as usize;
}

// UDP 发：io_uring 的 SENDMSG（msghdr、iovec、对方的地址都在 scratch 里）
pub fn ev_start_send_to(b: *Backend, e: *EvOp, r: SendToReq) Start {
    if (!ring_on(b)) return .pool;
    const u = &e.scratch as *UdpScratch;
    u.sa = to_sockaddr(r.to);
    u.iov = Iovec{ .base = #int_from_ptr(r.data.ptr), .len = r.data.len };
    u.msg = #zero(MsgHdr);
    u.msg.name = #int_from_ptr(&u.sa.bytes);
    u.msg.namelen = u.sa.len as u32;
    u.msg.iov = #int_from_ptr(&u.iov);
    u.msg.iovlen = 1;
    b.ring.submit(#int_from_ptr(e), 9, r.s.handle as i32, #int_from_ptr(&u.msg), 1, 0, 0); // IORING_OP_SENDMSG
    return .pending;
}

// UDP 收：io_uring 的 RECVMSG（发来的地址写在 scratch 里，等到完成才离开）
pub fn ev_start_recv_from(b: *Backend, e: *EvOp, r: RecvReq) Start {
    if (!ring_on(b)) return .pool;
    const u = &e.scratch as *UdpScratch;
    u.from = #zero([28]u8);
    u.iov = Iovec{ .base = #int_from_ptr(r.buf.ptr), .len = r.buf.len };
    u.msg = #zero(MsgHdr);
    u.msg.name = #int_from_ptr(&u.from);
    u.msg.namelen = 28;
    u.msg.iov = #int_from_ptr(&u.iov);
    u.msg.iovlen = 1;
    b.ring.submit(#int_from_ptr(e), 10, r.s.handle as i32, #int_from_ptr(&u.msg), 1, 0, 0); // IORING_OP_RECVMSG
    return .pending;
}

pub fn ev_finish_recv_from(b: *Backend, e: *EvOp, s: Socket, canceled: bool) !Datagram {
    _ = b;
    _ = s;
    const u = &e.scratch as *UdpScratch;
    if (e.os.res < 0) return if (canceled_or(e, canceled)) error.canceled else net_error_code(-e.os.res);
    return Datagram{ .len = e.os.res as usize, .from = sockaddr_address(&u.from) ?? Address.ip4(0, 0, 0, 0, 0) };
}

// 等子进程结束（不响应取消）：pidfd 交给 io_uring 等可读；pidfd_open 不行（5.3 以前的内核）时就地阻塞地等
pub fn ev_start_process_wait(b: *Backend, e: *EvOp, c: *Child) Start {
    if (!ring_on(b)) return .pool;
    const pidfd = syscall(434, c.handle as i32, 0 as u32) as i32; // pidfd_open
    if (pidfd < 0) return .here;
    e.aux = pidfd as usize;
    b.ring.submit(#int_from_ptr(e), 6, pidfd, 0, 0, 0, 1); // IORING_OP_POLL_ADD，POLLIN：进程结束时 pidfd 可读
    return .uncancelable;
}

pub fn ev_finish_process_wait(b: *Backend, e: *EvOp, c: *Child) u32 {
    _ = b;
    _ = close(e.aux as i32);
    return wait_blocking(c); // 已经结束了：waitpid 马上收掉
}

// ---------------------------------------------------------------- io_uring（直接用系统调用，不靠 liburing）

// 挂在环里的 eventfd 的 READ 的 user_data（EvOp 的地址至少按 8 对齐，取消请求是 0）
const wake_mark: usize = 1;

const Sqe = struct { // struct io_uring_sqe（64 字节）
    opcode: u8,
    flags: u8,
    ioprio: u16,
    fd: i32,
    off: u64,
    addr: u64,
    len: u32,
    rw_flags: u32,
    user_data: u64,
    buf_index: u16,
    personality: u16,
    splice_fd_in: i32,
    addr3: u64,
    pad: u64,
};
const Cqe = struct { user_data: u64, res: i32, flags: u32 };
const SqOffsets = struct {
    head: u32,
    tail: u32,
    ring_mask: u32,
    ring_entries: u32,
    flags: u32,
    dropped: u32,
    array: u32,
    resv1: u32,
    user_addr: u64
};
const CqOffsets = struct {
    head: u32,
    tail: u32,
    ring_mask: u32,
    ring_entries: u32,
    overflow: u32,
    cqes: u32,
    flags: u32,
    resv1: u32,
    user_addr: u64
};
const UringParams = struct {
    sq_entries: u32,
    cq_entries: u32,
    flags: u32,
    sq_thread_cpu: u32,
    sq_thread_idle: u32,
    features: u32,
    wq_fd: u32,
    resv: [3]u32,
    sq_off: SqOffsets,
    cq_off: CqOffsets,
};
const GetEventsArg = struct { sigmask: u64, sigmask_sz: u32, pad: u32, ts: u64 };
const Iovec = struct { base: usize, len: usize };
const MsgHdr = struct {
    name: usize,
    namelen: u32,
    iov: usize,
    iovlen: usize,
    control: usize,
    controllen: usize,
    flags: i32
}; // struct msghdr（56 字节）

// 环都是共享映射：地址存成整数，用到时按偏移取（内核那边并发地读写头尾，按 acquire / release 读写）
const Uring = struct {
    fd: i32,
    ring: usize,
    ring_size: usize,
    sqes: usize,
    sqes_size: usize,
    sq_off: SqOffsets,
    cq_off: CqOffsets,
    sq_entries: u32,
    sq_mask: u32,
    cq_mask: u32,
    unsubmitted: u32,

    fn none() Uring {
        var u = #zero(Uring);
        u.fd = -1;
        return u;
    }

    fn init() Uring {
        if (!has_uring) return none();
        // BASALT_NO_URING=1：当作起不来，测没有 io_uring 时的做法（macOS、qemu-user、老内核走的那条）：整组测试都能走它
        if (getenv("BASALT_NO_URING") != null) return none();
        var p = #zero(UringParams);
        const fd = syscall(425, 256 as u32, &p) as i32; // io_uring_setup
        if (fd < 0) return none();
        if (p.features & 1 == 0 or p.features & (1 << 8) == 0) { // IORING_FEAT_SINGLE_MMAP、IORING_FEAT_EXT_ARG
            _ = close(fd);
            return none();
        }
        const sq_size = (p.sq_off.array as usize) + (p.sq_entries as usize) * 4;
        const cq_size = (p.cq_off.cqes as usize) + (p.cq_entries as usize) * 16;
        const ring_size = #max(sq_size, cq_size);
        const ring = posix.mmap(null, ring_size, 3, posix.map_shared_populate, fd, 0); // PROT_READ | PROT_WRITE、IORING_OFF_SQ_RING
        if (ring == ~(0 as usize)) { // MAP_FAILED
            _ = close(fd);
            return none();
        }
        const sqes_size = (p.sq_entries as usize) * 64;
        const sqes = posix.mmap(null, sqes_size, 3, posix.map_shared_populate, fd, 0x10000000); // IORING_OFF_SQES
        if (sqes == ~(0 as usize)) {
            _ = posix.munmap(ring, ring_size);
            _ = close(fd);
            return none();
        }
        var u = Uring{
            .fd,
            .ring,
            .ring_size,
            .sqes,
            .sqes_size,
            .sq_off = p.sq_off,
            .cq_off = p.cq_off,
            .sq_entries = p.sq_entries,
            .sq_mask = 0,
            .cq_mask = 0,
            .unsubmitted = 0,
        };
        u.sq_mask = u.word(p.sq_off.ring_mask).*;
        u.cq_mask = u.word(p.cq_off.ring_mask).*;
        return u;
    }

    fn deinit(self: *Uring) void {
        if (self.fd < 0) return;
        _ = posix.munmap(self.sqes, self.sqes_size);
        _ = posix.munmap(self.ring, self.ring_size);
        _ = close(self.fd);
        self.fd = -1;
    }

    fn word(self: *const Uring, off: u32) *u32 {
        return #ptr_from_int(*u32, self.ring + (off as usize));
    }

    // 完成队列的第 head 个（按掩码绕回）
    fn cqe(self: *const Uring, head: u32) *const Cqe {
        return #ptr_from_int(
            *const Cqe, self.ring + (self.cq_off.cqes as usize) + ((head & self.cq_mask) as usize) * 16
        );
    }

    // 填一个 SQE（交给内核留到下次 enter 一起）；环满了先交一次。user 是完成时认它用的（EvOp 的地址；取消请求是 0）、
    // flags 放在 rw_flags 那个联合里（accept_flags / msg_flags）
    fn submit(self: *Uring, user: usize, opcode: u8, fd: i32, addr: usize, len: u32, off: u64, flags: u32) void {
        const tail = self.word(self.sq_off.tail).*;
        if (tail -% #atomic_load(self.word(self.sq_off.head), .acquire) >= self.sq_entries) {
            const r = syscall(426, self.fd, self.unsubmitted, 0 as u32, 0 as u32, 0 as usize, 0 as usize); // io_uring_enter
            if (r > 0) self.unsubmitted -= r as u32;
        }
        const idx = tail & self.sq_mask;
        const sqe = #ptr_from_int(*Sqe, self.sqes + (idx as usize) * 64);
        sqe.* = #zero(Sqe);
        sqe.opcode = opcode;
        sqe.fd = fd;
        sqe.addr = addr as u64;
        sqe.len = len;
        sqe.off = off;
        sqe.rw_flags = flags;
        sqe.user_data = user as u64;
        #ptr_from_int(*u32, self.ring + (self.sq_off.array as usize) + (idx as usize) * 4).* = idx;
        #atomic_store(self.word(self.sq_off.tail), tail +% 1, .release);
        self.unsubmitted += 1;
    }

    // 撤掉 user_data 是 target 的那个操作（IORING_OP_ASYNC_CANCEL）：它带着 -ECANCELED 完成；这个请求自己的 user_data 是 0
    fn cancel(self: *Uring, target: usize) void {
        self.submit(0, 14, -1, target, 0, 0, 0);
    }

    // 交上攒着的 SQE、等至少一个完成（最多 timeout 纳秒）
    fn enter(self: *Uring, timeout: ?u64) void {
        var ts: posix.KernelTimespec = undefined;
        var arg = GetEventsArg{ .sigmask = 0, .sigmask_sz = 8, .pad = 0, .ts = 0 };
        if (timeout != null) {
            ts = posix.KernelTimespec.from_ns(timeout);
            arg.ts = #int_from_ptr(&ts) as u64;
        }
        const r = syscall(426, self.fd, self.unsubmitted, 1 as u32, (1 | 8) as u32, &arg, 24 as usize); // GETEVENTS | EXT_ARG
        if (r >= 0) {
            self.unsubmitted -= #min(r as u32, self.unsubmitted);
        } else {
            const e = errno();
            if (e != 62 and e != 4 and e != 16) #panic("io.Evented: io_uring_enter failed"); // ETIME、EINTR、EBUSY
        }
    }
};

extern fn syscall(n: isize, ...) isize; // long syscall(long, ...)
extern fn close(fd: i32) i32;
extern fn eventfd(initval: u32, flags: i32) i32;
extern fn write(fd: i32, data: *const u64, n: usize) isize;
extern fn read(fd: i32, data: *u64, n: usize) isize;
extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;
const PollFd = struct { fd: i32, events: i16, revents: i16 };
extern fn poll(fds: *PollFd, n: usize, timeout: i32) i32; // nfds_t 是 unsigned long

// ---------------------------------------------------------------- 测试

import std.core.testing;
import ..fs.{File, Io, OpenOptions, RecvReq, SendToReq, WatchReq, no_offset};
import ..net.{Address, Datagram, SockAddr, Socket, UnixAddr};
import ..process.{Child, Command};
import ..fs.{blocking, errno, open_file, read_file, run_blocking, sleep_thread, watch_open_path, write_file};
import ..net.{
    close_sock, net_error_code, new_local_socket, new_socket, set_nodelay, sockaddr_address, to_sockaddr, unix_sockaddr
};
import ..process.{spawn_child, wait_blocking};

fn add_one(x: u32) u32 {
    return x + 1;
}

fn degraded_work(fs: Io, a: mem.Allocator, ok: *bool) void {
    const path = "basalt-out/evented_no_uring.tmp";
    defer blocking().delete(path) catch {};
    write_file(fs, path, "降级照样能用") catch return;
    const text = read_file(fs, a, path) catch return;
    const n = run_blocking(fs, add_one, .{41 as u32}); // 交给常驻线程、做完经 eventfd 叫醒循环
    ok.* = text == "降级照样能用" and n == 42;
    mem.free(a, text);
}

// io_uring 起不来（老内核、禁了它的容器、qemu-user）时不用配置：自动退回常驻线程 + eventfd。本地和 GitHub 的机器都有 io_uring，
// 平常走不到这条路，这里把环换成“没有”（同 io_uring_setup 失败时）跑一遍
test "事件版：没有 io_uring 时自动退回，照样能用" {
    const a = testing.allocator();
    var ev = try Evented.init(a, .{});
    defer ev.deinit();
    ev.os.ring.deinit();
    ev.os.ring = Uring.none();
    var ok = false;
    ev.run(degraded_work, .{ ev.io(), a, &ok });
    try #expect(ok);
}

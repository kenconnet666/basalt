//*
就绪后端：没有 io_uring 的系统上（macOS、安卓的应用里、禁了 io_uring 的容器——Docker 默认就禁）事件循环怎么等（2026-12-28 自己定的）。
套接字、管道、终端、inotify、子进程：先试着做一次（不等），要等的登记到 kqueue（macOS）/ epoll（Linux、安卓），可读可写了再做，
所以多少个连接在等都不占线程，取消、限时、关掉句柄马上就有结果。以前这些都交给常驻线程阻塞地等：最多四个一起等，等着的撤不掉，
macOS 上 http.serve 停不下来、五个连接就全卡住。普通文件（总是就绪的）、要阻塞的函数照旧交给常驻线程。

一个句柄上可以有几个在等（两个协程都在收）：每个方向一条队，先来的先做。登记都是一次性的（ONESHOT），队里还有人就再登记。
evented_os.posix.bsl 的 ev_ 函数在环起不来时用它。
*//

import builtin;
import std.core.collections.{HashMap, RawList};
import std.core.mem;
import std.sys.posix;
import ..fs.{RecvReq, SendToReq};
import ..net.{to_sockaddr};

// 一个句柄上等着的：可读的、可写的各一条队（经 EvOp.os.next 串着）
const Waits = struct { in: ?*EvOp = null, out: ?*EvOp = null };

// WASI 两样都没有：照旧就地等
const has_epoll = builtin.os == .linux or posix.bionic;

// 连着这么多次不用等就做完以后，下一次排到循环里去：一个总是有东西收的协程不能让别的一直轮不上
const most_in_a_row: u32 = 64;

const canceled_res: i32 = -125; // 同 io_uring 的 -ECANCELED（canceled_or 认它）

pub const Readiness = struct {
    a: mem.Allocator,
    fd: i32 = -1, // epoll / kqueue 的；< 0 是没有
    waits: HashMap(i32, Waits) = .{},
    exits: HashMap(i32, *EvOp) = .{}, // macOS：等同一个子进程结束的（进程号 → 一串，经 EvOp.os.next）
    finished: RawList(*EvOp) = .{}, // 做完了、还没交回去的（结果在 e.os.res 里）
    handed: usize = 0, // 前面的几个交回去了
    in_a_row: u32 = 0,

    pub fn init(a: mem.Allocator) Readiness {
        return .{ .a, .fd = if (posix.darwin) kqueue() else if (has_epoll) epoll_create1(posix.o_cloexec) else -1 };
    }

    pub fn deinit(self: *Readiness) void {
        if (self.fd >= 0) _ = close(self.fd);
        self.waits.deinit(self.a);
        self.exits.deinit(self.a);
        self.finished.deinit(self.a);
    }

    /// 别的线程叫醒循环用的那一头：一直登记着
    pub fn watch_wake(self: *Readiness, fd: i32) bool {
        if (posix.darwin) return self.change(fd as usize, evfilt_read, ev_add, 0) == 0;
        var ev = EpollEvent.of(epoll_in, fd);
        return epoll_ctl(self.fd, epoll_ctl_add, fd, &ev) == 0;
    }

    /// 开始一个操作：try_now 的先试一次（套接字，不会等住），做不了的排队等就绪
    pub fn start(self: *Readiness, e: *EvOp, fd: i32, out: bool, try_now: bool) Start {
        e.os = .{ .res = 0, .fd, .out, .next = null };
        if (try_now and self.in_a_row < most_in_a_row and !self.busy(fd, out)) {
            const r = attempt(e);
            if (r != -posix.eagain) {
                self.in_a_row += 1;
                e.os.res = r;
                return .ready;
            }
        }
        self.in_a_row = 0;
        const w = self.waits.get_or_put(self.a, fd, .{});
        var last = if (out) &w.out else &w.in;
        while (last.*) |x| last = &x.os.next;
        last.* = e;
        if (self.arm(fd, w, out)) return .pending;
        _ = self.unlink(e); // 登记不上（epoll 不收普通文件）：交给常驻线程
        return .pool;
    }

    // 这个方向上已经有人在等：排在它后面，不抢
    fn busy(self: *Readiness, fd: i32, out: bool) bool {
        const w = self.waits.get(fd) ?? return false;
        return (if (out) w.out else w.in) != null;
    }

    // 等子进程结束（macOS：NOTE_EXIT；已经结束了的登记不上，直接收）。kqueue 里一个进程号只有一条登记，再登记是改它：几个一起等的
    // 串在一起、只登记一次（2027-01-02：以前后来的把前面的盖掉，只叫醒得了最后一个）
    pub fn start_exit(self: *Readiness, e: *EvOp, pid: i32) Start {
        e.os = .{ .res = 0, .fd = -1, .out = false, .next = null };
        if (self.exits.get_ptr(pid)) |first| {
            e.os.next = first.*;
            first.* = e;
            return .uncancelable;
        }
        if (self.change(pid as usize, evfilt_proc, ev_add | ev_oneshot, note_exit) != 0) return .ready;
        self.exits.put(self.a, pid, e);
        return .uncancelable;
    }

    fn exited(self: *Readiness, pid: i32) void {
        var at = self.exits.remove(pid);
        while (at) |e| {
            at = e.os.next;
            self.finish(e, 0);
        }
    }

    // 登记（或者再登记）一次：w 是这个句柄上还在等的
    fn arm(self: *Readiness, fd: i32, w: *const Waits, out: bool) bool {
        if (posix.darwin)
            return self.change(fd as usize, if (out) evfilt_write else evfilt_read, ev_add | ev_oneshot, 0) == 0;
        const want = (if (w.in != null) epoll_in | epoll_rdhup else 0) | (if (w.out != null) epoll_out else 0);
        var ev = EpollEvent.of(want | epoll_oneshot, fd);
        if (epoll_ctl(self.fd, epoll_ctl_mod, fd, &ev) == 0) return true;
        return posix.errno() == posix.enoent and epoll_ctl(self.fd, epoll_ctl_add, fd, &ev) == 0; // 第一次
    }

    fn change(self: *Readiness, ident: usize, filter: i16, flags: u16, fflags: u32) i32 {
        const k = Kevent{ .ident, .filter, .flags, .fflags, .data = 0, .udata = 0 };
        return kevent(self.fd, &k, 1, null, 0, null);
    }

    fn finish(self: *Readiness, e: *EvOp, res: i32) void {
        e.os.res = res;
        self.finished.push(self.a, e);
    }

    // 从队里拿出来；不在队里（已经做完了）是 false
    fn unlink(self: *Readiness, e: *EvOp) bool {
        const w = self.waits.get_ptr(e.os.fd) ?? return false;
        var at = if (e.os.out) &w.out else &w.in;
        while (at.*) |x| {
            if (x == e) {
                at.* = e.os.next;
                if (w.in == null and w.out == null) _ = self.waits.remove(e.os.fd);
                return true;
            }
            at = &x.os.next;
        }
        return false;
    }

    /// 不等了（取消、到时间了）
    pub fn cancel(self: *Readiness, e: *EvOp) void {
        if (self.unlink(e)) self.finish(e, canceled_res);
    }

    /// 句柄要关了：在它上面等的都带着错完成（关掉以后再也等不到它就绪）
    pub fn forget(self: *Readiness, fd: i32) void {
        if (self.fd < 0) return;
        const w = self.waits.remove(fd) ?? return;
        for list in [_]?*EvOp{ w.in, w.out } {
            var at = list;
            while (at) |e| {
                at = e.os.next;
                self.finish(e, -9); // EBADF：error.closed
            }
        }
    }

    /// 等到有就绪的、到 timeout 纳秒（空是一直等）、或者别的线程叫（wake 可读：给 true）；就绪了的当场做
    pub fn wait(self: *Readiness, timeout: ?u64, wake: i32) bool {
        const limit: ?u64 = if (self.handed < self.finished.items.len) 0 else timeout; // 有做完还没交的：只看一眼
        var woken = false;
        if (posix.darwin) {
            var evs: [64]Kevent = undefined;
            // 等得太久 kevent 直接报 EINVAL（Go 的运行时也为它截到一百万秒）：早醒一次没关系，循环会再等
            const most = #min(limit ?? 0, 1_000_000 * 1_000_000_000);
            const ts = Timespec{ .sec = (most / 1_000_000_000) as i64, .nsec = (most % 1_000_000_000) as i64 };
            const n = kevent(self.fd, null, 0, &evs, 64, if (limit == null) null else &ts);
            for *k in evs[0 .. #max(n, 0) as usize] {
                if (k.filter == evfilt_proc) self.exited(k.ident as i32)
                else if (k.ident as i32 == wake) woken = true
                else self.ready(k.ident as i32, k.filter == evfilt_write);
            }
        } else {
            var evs: [64]EpollEvent = undefined;
            const ms: i32 = if (limit) |x| #min((x + 999_999) / 1_000_000, 0x7FFF_FFFF) as i32 else -1;
            const n = epoll_wait(self.fd, &evs, 64, ms);
            for *k in evs[0 .. #max(n, 0) as usize] {
                const fd = k.fd();
                if (fd == wake) {
                    woken = true;
                    continue;
                }
                const broken = k.events & (epoll_err | epoll_hup) != 0; // 出错、对面关了：两边都做一次，自己拿到错
                if (broken or k.events & (epoll_in | epoll_rdhup) != 0) self.ready(fd, false);
                if (broken or k.events & epoll_out != 0) self.ready(fd, true);
                if (self.waits.get_ptr(fd)) |w| _ = self.arm(fd, w, w.in == null); // 一次性的：还有人等就再登记（两个方向一起）
            }
        }
        return woken;
    }

    // fd 的一个方向就绪了：从队头起能做的都做掉
    fn ready(self: *Readiness, fd: i32, out: bool) void {
        const w = self.waits.get_ptr(fd) ?? return;
        const first = if (out) &w.out else &w.in;
        while (first.*) |e| {
            const r = attempt(e);
            if (r == -posix.eagain) break;
            first.* = e.os.next;
            self.finish(e, r);
            if (e.op.req in .{ .read, .write, .watch_read }) break; // 管道上的读写会等住：就绪一次只做一次
        }
        if (w.in == null and w.out == null) _ = self.waits.remove(fd)
        else if (posix.darwin and first.* != null) _ = self.arm(fd, w, out);
    }

    /// 做完了的下一个
    pub fn next(self: *Readiness) ?*EvOp {
        if (self.handed == self.finished.items.len) {
            self.finished.clear();
            self.handed = 0;
            return null;
        }
        self.handed += 1;
        return self.finished.items[self.handed - 1];
    }
};

// 现在就做：字节数、新的句柄、0；出错是 -errno，还得等的是 -EAGAIN
fn attempt(e: *EvOp) i32 {
    const fd = e.os.fd;
    // macOS 上发的不认 MSG_DONTWAIT：对面收得慢、这边攒满了就把整个循环等住（2026-12-29，限时的发在 CI 上卡到 600 秒）。
    // 套接字设成不等的、不再换回来：阻塞版碰到不等的自己会等（net 的 again）
    if (posix.darwin and e.op.req in .{ .send, .send_to }) posix.set_nonblock(fd, true);
    while (true) {
        const n: isize = switch (e.op.req) {
            .accept, .local_accept => accept_now(fd),
            .connect => return -posix.socket_error(fd), // 连上了还是没连上
            .recv => |r| recv(fd, r.buf.ptr, r.buf.len, posix.msg_dontwait),
            .send => |x| send(fd, x.data.ptr, x.data.len, posix.msg_dontwait | posix.msg_nosignal),
            .recv_from => |r| recv_from_now(e, r),
            .send_to => |x| send_to_now(fd, x),
            .read => |r| read(fd, r.buf.ptr, r.buf.len),
            .write => |w| write(fd, w.data.ptr, #min(w.data.len, 512)), // 说可写的管道至少装得下 PIPE_BUF 个（POSIX 至少 512），不会等住
            .watch_read => |w| read(fd, w.buf.ptr, w.buf.len),
            else => 0, // 子进程结束了：pidfd 可读
        };
        if (n >= 0) return n as i32;
        const err = posix.errno();
        if (err != posix.eintr) return if (err == ewouldblock) -posix.eagain else -err;
    }
}

const ewouldblock = posix.eagain;

fn accept_now(fd: i32) isize {
    return posix.accept_cloexec(fd) as isize; // BSD 上接来的跟着监听的那个，也是不等的：正好（见 attempt）
}

fn recv_from_now(e: *EvOp, r: RecvReq) isize {
    const from = &e.scratch as *[28]u8;
    from.* = #zero([28]u8);
    var len: u32 = 28;
    return recvfrom(e.os.fd, r.buf.ptr, r.buf.len, posix.msg_dontwait, from, &len);
}

fn send_to_now(fd: i32, x: SendToReq) isize {
    var sa = to_sockaddr(x.to);
    return sendto(fd, x.data.ptr, x.data.len, posix.msg_dontwait | posix.msg_nosignal, &sa.bytes, sa.len as u32);
}

const Timespec = struct { sec: i64, nsec: i64 };

// ---------------------------------------------------------------- epoll

const epoll_in: u32 = 0x1;
const epoll_out: u32 = 0x4;
const epoll_err: u32 = 0x8;
const epoll_hup: u32 = 0x10;
const epoll_rdhup: u32 = 0x2000;
const epoll_oneshot: u32 = 1 << 30;
const epoll_ctl_add: i32 = 1;
const epoll_ctl_mod: i32 = 3;

// struct epoll_event：x86（32 位、64 位）上紧排，12 个字节；别的架构上 data 按 8 对齐
const EpollEvent = struct {
    const tight = builtin.arch == "x86_64" or builtin.arch == "i686";
    events: u32,
    data: [if (tight) 2 else 3]u32,

    fn of(events: u32, fd: i32) EpollEvent {
        var e = EpollEvent{ .events, .data = #zero([if (tight) 2 else 3]u32) };
        e.data[if (tight) 0 else 1] = fd as u32;
        return e;
    }

    fn fd(self: *const EpollEvent) i32 { return self.data[if (tight) 0 else 1] as i32; }
};

extern fn epoll_create1(flags: i32) i32;
extern fn epoll_ctl(ep: i32, op: i32, fd: i32, ev: *EpollEvent) i32;
extern fn epoll_wait(ep: i32, evs: *[64]EpollEvent, most: i32, ms: i32) i32;

// ---------------------------------------------------------------- kqueue

const evfilt_read: i16 = -1;
const evfilt_write: i16 = -2;
const evfilt_proc: i16 = -5;
const ev_add: u16 = 0x1;
const ev_oneshot: u16 = 0x10;
const note_exit: u32 = 0x8000_0000;

const Kevent = struct { ident: usize, filter: i16, flags: u16, fflags: u32, data: isize, udata: usize };

extern fn kqueue() i32;
extern fn kevent(kq: i32, changes: ?*const Kevent, n: i32, evs: ?*[64]Kevent, most: i32, timeout: ?*const Timespec) i32;

extern fn close(fd: i32) i32;
extern fn read(fd: i32, buf: [*]u8, n: usize) isize;
extern fn write(fd: i32, buf: [*]const u8, n: usize) isize;
extern fn recv(fd: i32, buf: [*]u8, n: usize, flags: i32) isize;
extern fn send(fd: i32, buf: [*]const u8, n: usize, flags: i32) isize;
extern fn recvfrom(fd: i32, buf: [*]u8, n: usize, flags: i32, from: *[28]u8, len: *u32) isize;
extern fn sendto(fd: i32, buf: [*]const u8, n: usize, flags: i32, to: *const [28]u8, len: u32) isize;

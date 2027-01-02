// 没有系统的目标（网页里的 wasm、单片机；build.md 第 1 节的变体）：没有异步 IO，ev_init 就报 unsupported，别的都走不到
import std.core.mem;
import ..fs.{File, LockReq, OpenOptions, RecvReq, SendToReq, WatchReq};
import ..net.{Address, Datagram, Socket};
import ..process.{Child};

pub const Backend = struct {};

pub const OsOp = struct {};

pub fn ev_init(a: mem.Allocator) !Backend {
    _ = a;
    return error.unsupported;
}

pub fn ev_deinit(b: *Backend) void {
    _ = b;
    unreachable;
}

pub fn ev_arm(b: *Backend) bool {
    _ = b;
    unreachable;
}

pub fn ev_armed(b: *const Backend) bool {
    _ = b;
    unreachable;
}

pub fn ev_notify(b: *Backend) void {
    _ = b;
    unreachable;
}

pub fn ev_wait(b: *Backend, timeout: ?u64) void {
    _ = b;
    _ = timeout;
    unreachable;
}

pub fn ev_next(b: *Backend) ?Completion {
    _ = b;
    unreachable;
}

pub fn ev_cancel(b: *Backend, e: *EvOp) void {
    _ = b;
    _ = e;
    unreachable;
}

pub fn ev_open(b: *Backend, path: []const u8, opts: OpenOptions) !File {
    _ = b;
    _ = path;
    _ = opts;
    unreachable;
}

pub fn ev_forget(b: *Backend, h: i64) void {
    _ = b;
    _ = h;
    unreachable;
}

pub fn ev_owns_file(b: *const Backend, h: i64) bool {
    _ = b;
    _ = h;
    unreachable;
}

pub fn ev_adopt_socket(b: *Backend, s: Socket, v6: bool) !void {
    _ = b;
    _ = s;
    _ = v6;
    unreachable;
}

pub fn ev_forget_socket(b: *Backend, h: i64) void {
    _ = b;
    _ = h;
    unreachable;
}

pub fn ev_watch_open(b: *Backend, path: []const u8) !i64 {
    _ = b;
    _ = path;
    unreachable;
}

pub const ev_slow_spawn = false;

// 要接给子进程的文件：这里的文件有自己的位置，直接给
pub fn ev_lend(b: *Backend, f: File, input: bool) !?File {
    _ = b;
    _ = f;
    _ = input;
    return null;
}

pub fn ev_adopt_child(b: *Backend, c: *Child) !void {
    _ = b;
    _ = c;
}

pub fn ev_after_pool(b: *Backend, e: *EvOp) void {
    _ = b;
    _ = e;
    unreachable;
}

pub fn ev_start_rw(b: *Backend, e: *EvOp, f: File, addr: usize, len: usize, offset: u64, is_write: bool) Start {
    _ = b;
    _ = e;
    _ = f;
    _ = addr;
    _ = len;
    _ = offset;
    _ = is_write;
    unreachable;
}

pub fn ev_finish_rw(b: *Backend, e: *EvOp, f: File, offset: u64, is_write: bool, canceled: bool) !usize {
    _ = b;
    _ = e;
    _ = f;
    _ = offset;
    _ = is_write;
    _ = canceled;
    unreachable;
}

pub fn ev_start_watch(b: *Backend, e: *EvOp, w: WatchReq) Start {
    _ = b;
    _ = e;
    _ = w;
    unreachable;
}

pub fn ev_finish_watch(b: *Backend, e: *EvOp, canceled: bool) !usize {
    _ = b;
    _ = e;
    _ = canceled;
    unreachable;
}

// 文件锁没有异步的接口：Evented.lock_file 隔一会儿试一次，不交到这里来
pub const ev_waits_for_lock = false;

pub fn ev_start_lock(b: *Backend, e: *EvOp, l: LockReq) Start {
    _ = b;
    _ = e;
    _ = l;
    return .pool;
}

pub fn ev_finish_lock(b: *Backend, e: *EvOp) !usize {
    _ = b;
    _ = e;
    unreachable;
}

pub fn ev_start_accept(b: *Backend, e: *EvOp, l: Socket, local: bool) Start {
    _ = b;
    _ = e;
    _ = l;
    _ = local;
    unreachable;
}

pub fn ev_finish_accept(b: *Backend, e: *EvOp, l: Socket, local: bool, canceled: bool) !Socket {
    _ = b;
    _ = e;
    _ = l;
    _ = local;
    _ = canceled;
    unreachable;
}

pub fn ev_start_connect(b: *Backend, e: *EvOp, addr: Address) Start {
    _ = b;
    _ = e;
    _ = addr;
    unreachable;
}

pub fn ev_start_local_connect(b: *Backend, e: *EvOp, path: []const u8) Start {
    _ = b;
    _ = e;
    _ = path;
    unreachable;
}

pub fn ev_finish_connect(b: *Backend, e: *EvOp, tcp: bool, canceled: bool) !Socket {
    _ = b;
    _ = e;
    _ = tcp;
    _ = canceled;
    unreachable;
}

pub fn ev_start_sock(b: *Backend, e: *EvOp, s: Socket, addr: usize, len: usize, is_send: bool) Start {
    _ = b;
    _ = e;
    _ = s;
    _ = addr;
    _ = len;
    _ = is_send;
    unreachable;
}

pub fn ev_finish_sock(b: *Backend, e: *EvOp, s: Socket, canceled: bool) !usize {
    _ = b;
    _ = e;
    _ = s;
    _ = canceled;
    unreachable;
}

pub fn ev_start_send_to(b: *Backend, e: *EvOp, r: SendToReq) Start {
    _ = b;
    _ = e;
    _ = r;
    unreachable;
}

pub fn ev_start_recv_from(b: *Backend, e: *EvOp, r: RecvReq) Start {
    _ = b;
    _ = e;
    _ = r;
    unreachable;
}

pub fn ev_finish_recv_from(b: *Backend, e: *EvOp, s: Socket, canceled: bool) !Datagram {
    _ = b;
    _ = e;
    _ = s;
    _ = canceled;
    unreachable;
}

pub fn ev_start_process_wait(b: *Backend, e: *EvOp, c: *Child) Start {
    _ = b;
    _ = e;
    _ = c;
    unreachable;
}

pub fn ev_finish_process_wait(b: *Backend, e: *EvOp, c: *Child) u32 {
    _ = b;
    _ = e;
    _ = c;
    unreachable;
}

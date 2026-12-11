//! 事件版 Io（std.md 第 3.3 节，自己写，参考 libuv、Zig 0.17 的 std.Io、zio）：一个线程上的事件循环 + 有栈协程（std.co.Fiber）。
//!
//!     var ev = try io.Evented.init(a, .{});
//!     defer ev.deinit();
//!     ev.run(serve, .{ ev.io(), a });               // serve 跑在一个协程里；它和它起的协程等 IO 时让出给循环
//!
//! 做法：Io 的 spawn（io.Group.spawn 经它）起一个协程放进就绪队列；协程等 IO、计时器、futex 时登记好叫醒它的东西再让出（co.park），
//! 循环跑完就绪的协程以后等系统（带上最近的计时器做超时），完成的放回就绪队列。同一个时刻只有一个协程在跑，不用锁。
//! 后端：Windows 是 IOCP——文件按 FILE_FLAG_OVERLAPPED 打开、接到完成端口上，这样的句柄没有文件位置，顺序读写的位置记在循环里；
//! Linux 是 io_uring——读写提交 IORING_OP_READ / WRITE（顺序读写给偏移 -1 用文件自己的位置），等待带超时用 IORING_ENTER_EXT_ARG
//! （5.11 以后的内核），起不来（老内核、容器里禁了）时退回在循环的线程上直接读写。
//! 边界：run 在 f 返回时返回，还挂着的协程不管（用 Group 等它们做完）；还有协程没做完时 deinit 是错（panic）；
//! 所有协程都在等、又没有计时器和在飞的 IO 时是死锁（panic）；不在这个循环的协程里调 sleep / futex_wait 时退回阻塞的做法，
//! 循环打开的文件（Windows 上）只能在它的协程里读写；协程的栈默认 256 KB（read_file 在栈上放 64 KB 的缓冲），Windows 上一次提交全部。
//! 还没做：网络、进程、文件监视、select / 取消 / 超时；stat / 删除 / 改名 / 建目录 / 读目录在循环的线程上直接做（以后交给线程池或 io_uring）；
//! 别的线程叫醒循环里的协程（PostQueuedCompletionStatus / eventfd）；Windows 的计时器是毫秒级的；Windows 的栈按需提交。

import builtin;
import std.mem;
import std.time;
import std.co;
import std.sync;
import std.thread;
import std.collections.{Deque, PriorityQueue, List, HashMap};

pub const InitError = error{ system_resources, out_of_memory };

const Timer = struct { deadline: u64, seq: u64, fiber: *co.Fiber };

fn timer_less(a: *const Timer, b: *const Timer) bool {
    if (a.deadline != b.deadline) return a.deadline < b.deadline;
    return a.seq < b.seq;
}

const Waiter = struct { addr: *const u32, fiber: *co.Fiber };

// 停下来的协程在等什么（放在它自己的栈上，fiber.sched 指着）：取消时照它撤
const WaitKind = enum(u8) { timer, futex, os, uncancelable }; // futex、uncancelable（等子进程、等另一个线程）不响应取消
const Wait = struct {
    kind: WaitKind,
    seq: u64, // 计时器的序号
    handle: usize, // Windows：发起操作的句柄
    op: usize, // Windows：OVERLAPPED 的地址；Linux：SQE 的 user_data
};

fn park_on(fib: *co.Fiber, w: *Wait) void {
    fib.sched = w;
    co.park();
    fib.sched = null;
}

// Windows：循环打开的文件（overlapped）的顺序读写位置
const FilePos = struct { pos: u64, append: bool };

// 正在跑的循环（run 里设）：它的方法只在它自己的协程里让出
threadlocal var current_loop: ?*Evented = null;

pub const Evented = struct {
    a: mem.Allocator,
    stack_size: usize,
    wake_from_threads: bool,
    ready: Deque(*co.Fiber),
    timers: PriorityQueue(Timer),
    waiters: List(Waiter),
    files: HashMap(i64, FilePos),
    socks: HashMap(i64, bool), // Windows：循环建的、接到完成端口上的套接字（值是不是 IPv6）
    dead_timers: HashMap(u64, bool), // 它的协程被取消了的计时器（按序号；到期弹出来时丢掉，不碰它的协程）
    accept_ex: usize, // Windows：AcceptEx / ConnectEx 的地址（第一次用时经 WSAIoctl 拿）
    connect_ex: usize,
    live: usize, // spawn 起的还没做完的协程
    in_flight: usize, // 等着系统完成的 IO
    seq: u64,
    port: ?*anyopaque, // Windows：完成端口
    ring: Uring, // Linux：io_uring（fd < 0：没有，直接做）
    // Linux：别的线程叫醒循环里的协程——记进 remote（带锁）、写 eventfd；循环里一直挂着一个对它的 READ（第一次用时挂上）
    wake_fd: i32,
    wake_buf: u64,
    wake_armed: bool,
    remote_lock: sync.Mutex,
    remote: List(*co.Fiber),
    remote_wakes: List(RemoteWake), // Linux：别的线程的 futex_wake（循环的线程替它们叫）
    // call_blocking 的常驻线程：从 pool_jobs 里取活（第一次用时起，忙不过来时再加，最多 pool_max 个）
    pool_lock: sync.Mutex,
    pool_jobs: Deque(*Remote),
    pool_sem: sync.Semaphore,
    pool_threads: List(thread.Thread(void)),
    pool_busy: u32,
    pool_stop: bool,

    pub const Options = struct {
        stack_size: usize = 256 * 1024, // spawn 起的协程的栈
        // 别的线程（不是 run_blocking 交出去的）会 futex_wake 这个循环里等着的协程时设上：所有协程都在等时不当成死锁，等别的线程来叫
        wake_from_threads: bool = false,
    };

    pub fn init(a: mem.Allocator, opts: Options) InitError!Evented {
        var ev = Evented{
            .a = a,
            .stack_size = opts.stack_size,
            .wake_from_threads = opts.wake_from_threads,
            .ready = .{},
            .timers = PriorityQueue(Timer).init(timer_less),
            .waiters = .{},
            .files = .{},
            .socks = .{},
            .dead_timers = .{},
            .accept_ex = 0,
            .connect_ex = 0,
            .live = 0,
            .in_flight = 0,
            .seq = 0,
            .port = null,
            .ring = Uring.none(),
            .wake_fd = -1,
            .wake_buf = 0,
            .wake_armed = false,
            .remote_lock = .{},
            .remote = .{},
            .remote_wakes = .{},
            .pool_lock = .{},
            .pool_jobs = .{},
            .pool_sem = .{},
            .pool_threads = .{},
            .pool_busy = 0,
            .pool_stop = false,
        };
        if (builtin.os == .windows) {
            ev.port = CreateIoCompletionPort(#ptr_from_int(*anyopaque, 0xFFFFFFFFFFFFFFFF), null, 0, 1) orelse return error.system_resources;
        } else {
            ev.ring = Uring.init();
        }
        return ev;
    }

    pub fn deinit(self: *Evented) void {
        if (self.live != 0) #panic("io.Evented.deinit: coroutines are still running (wait for their group first)");
        self.ready.deinit(self.a);
        self.timers.deinit(self.a);
        self.waiters.deinit(self.a);
        self.files.deinit(self.a);
        self.socks.deinit(self.a);
        self.dead_timers.deinit(self.a);
        self.remote.deinit(self.a);
        self.remote_wakes.deinit(self.a);
        { // 常驻线程：叫它们退出、等它们做完
            scope g = self.pool_lock.lock();
            self.pool_stop = true;
        }
        self.pool_sem.release(self.pool_threads.items.len as u32);
        for (self.pool_threads.items) |*t| t.join();
        self.pool_threads.deinit(self.a);
        self.pool_jobs.deinit(self.a);
        if (builtin.os == .windows) {
            _ = CloseHandle(self.port);
        } else {
            self.ring.deinit(); // 挂着的 eventfd 的 READ 跟着环一起没
            if (self.wake_fd >= 0) _ = close(self.wake_fd);
        }
    }

    pub fn io(self: *Evented) Io {
        return self as Io;
    }

    /// 在一个协程（1 MB 的栈）里跑 f(args…) 到它返回：期间它和它起的协程等 IO 时让出给循环；返回 f 的返回值
    pub fn run(self: *Evented, f: $F, args: $A) #return_type(F) {
        var main = co.spawn(.{ .stack_size = 1024 * 1024 }, f, args) catch #panic("io.Evented.run: out of memory for the main coroutine");
        defer main.deinit();
        const outer = current_loop;
        current_loop = self;
        defer current_loop = outer;
        if (builtin.os != .windows) _ = self.arm_wake(); // 别的线程叫醒循环用的 eventfd 先挂上
        self.push_ready(main.fiber.?);
        self.loop(main.fiber.?);
        if (#return_type(F) == void) {
            return;
        } else {
            return main.result();
        }
    }

    // 跑就绪的协程、等系统，直到 main 做完
    fn loop(self: *Evented, main: *co.Fiber) void {
        while (!main.is_done()) {
            while (self.ready.pop_front()) |f| {
                f.resume();
                if (f.is_done() and f != main) {
                    self.live -= 1;
                    f.destroy();
                }
            }
            if (main.is_done()) return;
            var timeout: ?u64 = null;
            if (self.timers.peek()) |t| {
                const now = time.Instant.now().ns;
                timeout = if (t.deadline > now) t.deadline - now else 0;
            }
            if (timeout == null and self.in_flight == 0 and self.ready.is_empty() and !self.wake_from_threads) {
                #panic("io.Evented: every coroutine is waiting and nothing can wake them (a deadlock; set .wake_from_threads if another thread wakes them)");
            }
            if (!self.ready.is_empty()) timeout = 0; // 取消时叫醒的：只收一下已经完成的，不等
            self.wait_os(timeout);
            const now = time.Instant.now().ns;
            while (self.timers.peek()) |t| {
                if (t.deadline > now) break;
                _ = self.timers.pop();
                if (self.dead_timers.remove(t.seq) != null) continue; // 协程被取消时已经叫醒了（可能都做完了）
                self.push_ready(t.fiber);
            }
        }
    }

    fn push_ready(self: *Evented, f: *co.Fiber) void {
        self.ready.push_back(self.a, f) catch #panic("io.Evented: out of memory");
    }

    // 在这个循环的协程里时是当前协程（调用方登记好叫醒它的东西再 co.park）；不在是空（退回阻塞的做法）
    fn me(self: *Evented) ?*co.Fiber {
        const cur = current_loop orelse return null;
        if (cur != self) return null;
        return co.current();
    }

    // 等系统的完成（最多 timeout 纳秒，空是一直等），完成的协程放回就绪队列
    fn wait_os(self: *Evented, timeout: ?u64) void {
        if (builtin.os == .windows) {
            var entries: [64]OverlappedEntry = undefined;
            var n: u32 = 0;
            var ms: u32 = 0xFFFFFFFF; // INFINITE
            if (timeout) |t| ms = #min((t + 999999) / 1000000, 0xFFFFFFFE) as u32;
            if (GetQueuedCompletionStatusEx(self.port, &entries, 64, &n, ms, 0) == 0) {
                if (GetLastError() == 258) return; // WAIT_TIMEOUT
                #panic("io.Evented: GetQueuedCompletionStatusEx failed");
            }
            for (entries[0 .. (n as usize)]) |e| {
                if (e.key == wake_key) { // 别的线程的 futex_wake：地址放在 OVERLAPPED 的位置上，字节数是 all
                    self.futex_wake_local(#ptr_from_int(*const u32, #int_from_ptr(e.overlapped.?)), e.bytes != 0);
                    continue;
                }
                const op = e.overlapped.? as *WinOp;
                op.status = e.internal as u32;
                op.bytes = e.bytes;
                self.in_flight -= 1;
                self.push_ready(op.fiber);
            }
        } else if (self.ring.fd >= 0) {
            self.ring.wait(self, timeout);
        } else if (timeout) |t| {
            sleep_thread(.{ .ns = t });
        }
    }

    // ---------------------------------------------------------------- Io 的方法

    pub fn open(self: *Evented, path: []const u8, opts: OpenOptions) FsError!File {
        if (builtin.os == .windows) {
            const f = try open_file(path, opts, true);
            const h = #ptr_from_int(*anyopaque, f.handle as usize);
            if (CreateIoCompletionPort(h, self.port, 0, 0) == null) {
                _ = CloseHandle(h);
                return error.access_denied;
            }
            self.files.put(self.a, f.handle, .{ .pos = 0, .append = opts.append }) catch {
                _ = CloseHandle(h);
                return error.out_of_memory;
            };
            return f;
        }
        return open_file(path, opts, false);
    }

    pub fn close(self: *Evented, f: File) void {
        if (builtin.os == .windows) _ = self.files.remove(f.handle);
        var b: Blocking = .{};
        b.close(f);
    }

    pub fn read(self: *Evented, f: File, buf: []u8) FsError!usize {
        if (builtin.os == .windows) {
            if (self.files.get(f.handle)) |at| {
                const n = try self.win_rw(f, #int_from_ptr(buf.ptr), buf.len, at.pos, false);
                if (self.files.get_ptr(f.handle)) |p| p.pos += n; // 等的时候表可能变过：重新找
                return n;
            }
            var b: Blocking = .{};
            return b.read(f, buf);
        } else {
            return self.uring_or_blocking(f, #int_from_ptr(buf.ptr), buf.len, 0xFFFFFFFFFFFFFFFF, false);
        }
    }

    pub fn write(self: *Evented, f: File, data: []const u8) FsError!usize {
        if (builtin.os == .windows) {
            if (self.files.get(f.handle)) |at| {
                const off: u64 = if (at.append) 0xFFFFFFFFFFFFFFFF else at.pos; // 两半都是 0xFFFFFFFF：接在末尾
                const n = try self.win_rw(f, #int_from_ptr(data.ptr), data.len, off, true);
                if (self.files.get_ptr(f.handle)) |p| p.pos += n;
                return n;
            }
            var b: Blocking = .{};
            return b.write(f, data);
        } else {
            return self.uring_or_blocking(f, #int_from_ptr(data.ptr), data.len, 0xFFFFFFFFFFFFFFFF, true);
        }
    }

    pub fn read_at(self: *Evented, f: File, buf: []u8, offset: u64) FsError!usize {
        if (builtin.os == .windows) {
            if (!self.files.contains(f.handle)) {
                var b: Blocking = .{};
                return b.read_at(f, buf, offset);
            }
            return self.win_rw(f, #int_from_ptr(buf.ptr), buf.len, offset, false);
        } else {
            return self.uring_or_blocking(f, #int_from_ptr(buf.ptr), buf.len, offset, false);
        }
    }

    pub fn write_at(self: *Evented, f: File, data: []const u8, offset: u64) FsError!usize {
        if (builtin.os == .windows) {
            if (!self.files.contains(f.handle)) {
                var b: Blocking = .{};
                return b.write_at(f, data, offset);
            }
            return self.win_rw(f, #int_from_ptr(data.ptr), data.len, offset, true);
        } else {
            return self.uring_or_blocking(f, #int_from_ptr(data.ptr), data.len, offset, true);
        }
    }

    pub fn stat(self: *Evented, path: []const u8) FsError!Stat {
        return self.off_loop(stat_path, .{path});
    }

    pub fn delete(self: *Evented, path: []const u8) FsError!void {
        return self.off_loop(delete_path, .{path});
    }

    pub fn rename(self: *Evented, from: []const u8, to: []const u8) FsError!void {
        return self.off_loop(rename_path, .{ from, to });
    }

    pub fn make_dir(self: *Evented, path: []const u8) FsError!void {
        return self.off_loop(make_dir_path, .{path});
    }

    pub fn read_dir(self: *Evented, a: mem.Allocator, path: []const u8) FsError![]DirEntry {
        return self.off_loop(read_dir_path, .{ a, path });
    }

    pub fn sleep(self: *Evented, d: time.Duration) Canceled!void {
        if (self.me()) |fib| {
            if (fib.canceled) return error.canceled;
            self.seq += 1;
            const seq = self.seq;
            self.timers.push(self.a, .{ .deadline = time.Instant.now().ns + d.ns, .seq = seq, .fiber = fib }) catch #panic("io.Evented: out of memory");
            var w = Wait{ .kind = .timer, .seq = seq, .handle = 0, .op = 0 };
            park_on(fib, &w);
            if (fib.canceled) return error.canceled;
        } else {
            sleep_thread(d);
        }
    }

    /// 一个协程（放进就绪队列，循环接着跑它）；句柄就是它（做完以前有效）
    pub fn spawn(self: *Evented, start: *fn (?*anyopaque) void, ctx: ?*anyopaque) SpawnError!?*anyopaque {
        const f = co.spawn_raw(.{ .stack_size = self.stack_size }, start, ctx) catch return error.out_of_memory;
        self.live += 1;
        self.push_ready(f);
        return f;
    }

    /// 取消一个协程：置上标记；在睡的作废它的计时器、马上叫醒，在等系统的撤掉那个操作（Windows CancelIoEx、
    /// Linux IORING_OP_ASYNC_CANCEL），完成时它拿到 error.canceled；没在等的，下一个要等的操作直接返回 error.canceled。
    /// 等 futex（Group.wait）不算：组里的还没做完就不能走
    pub fn cancel(self: *Evented, unit: *anyopaque) void {
        const f = unit as *co.Fiber;
        if (f.canceled or f.is_done()) return;
        f.canceled = true;
        const p = f.sched orelse return;
        const w = p as *Wait;
        if (w.kind == .timer) {
            self.dead_timers.put(self.a, w.seq, true) catch #panic("io.Evented: out of memory");
            f.sched = null;
            self.push_ready(f);
        } else if (w.kind == .os) {
            if (builtin.os == .windows) {
                _ = CancelIoEx(#ptr_from_int(*anyopaque, w.handle), #ptr_from_int(*WinOverlapped, w.op));
            } else {
                self.ring.cancel(w.op);
            }
        }
    }

    pub fn futex_wait(self: *Evented, addr: *const u32, expect: u32) void {
        if (self.me()) |fib| {
            if (#atomic_load(addr, .acquire) != expect) return;
            self.waiters.push(self.a, .{ .addr = addr, .fiber = fib }) catch #panic("io.Evented: out of memory");
            var w = Wait{ .kind = .futex, .seq = 0, .handle = 0, .op = 0 };
            park_on(fib, &w);
        } else {
            _ = sync.futex_wait(addr, expect, null);
        }
    }

    // 等一个交给系统的操作做完：handle / op 是取消时要的（Windows：句柄和 OVERLAPPED；Linux：SQE 的 user_data）
    fn wait_op(self: *Evented, fib: *co.Fiber, handle: usize, op: usize) void {
        self.in_flight += 1;
        var w = Wait{ .kind = .os, .seq = 0, .handle = handle, .op = op };
        park_on(fib, &w);
    }

    /// 在循环的线程上直接叫；在别的线程上（run_blocking 的函数、别的线程里的 Queue.put……）请循环的线程去叫：
    /// Windows 投一个 key 是 wake_key 的完成包，Linux 记进 remote_wakes、写 eventfd
    pub fn futex_wake(self: *Evented, addr: *const u32, all: bool) void {
        if (current_loop) |cur| {
            if (cur == self) {
                self.futex_wake_local(addr, all);
                return;
            }
        }
        if (builtin.os == .windows) {
            _ = PostQueuedCompletionStatus(self.port, if (all) 1 else 0, wake_key, #ptr_from_int(*WinOverlapped, #int_from_ptr(addr)));
        } else if (self.wake_fd >= 0) { // 没挂上：循环还没跑过，没有协程在等
            {
                scope g = self.remote_lock.lock();
                self.remote_wakes.push(self.a, .{ .addr = addr, .all = all }) catch #panic("io.Evented: out of memory");
            }
            const one: u64 = 1;
            _ = write(self.wake_fd, &one, 8);
        }
        sync.futex_wake(addr, all); // 不在协程里等的（退回阻塞的做法）
    }

    fn futex_wake_local(self: *Evented, addr: *const u32, all: bool) void {
        var i: usize = 0;
        while (i < self.waiters.items.len) {
            if (self.waiters.items[i].addr != addr) {
                i += 1;
                continue;
            }
            const w = self.waiters.remove(i);
            self.push_ready(w.fiber);
            if (!all) break;
        }
        sync.futex_wake(addr, all); // 不在协程里等的（退回阻塞的做法）
    }

    // ---------------------------------------------------------------- 交给别的线程

    /// 交给常驻线程跑 start(ctx)，这个协程让出等它做完（做完时 Windows 投完成包、Linux 写 eventfd 叫醒循环）。
    /// 常驻线程第一次用时起，都忙着时再加，最多 pool_max 个；不在协程里、起不了线程、Linux 没有 io_uring 时就在这个线程上跑
    pub fn call_blocking(self: *Evented, start: *fn (?*anyopaque) void, ctx: ?*anyopaque) void {
        const cur = self.me();
        if (cur == null or (builtin.os != .windows and !self.arm_wake())) {
            start(ctx);
            return;
        }
        const fib = cur.?;
        var job = Remote{ .op = .{ .ov = zero_ov(0), .fiber = fib, .status = 0, .bytes = 0 }, .start = start, .ctx = ctx, .ev = self };
        var queued = false;
        {
            scope g = self.pool_lock.lock();
            const n = self.pool_threads.items.len;
            if (n < pool_max and self.pool_busy + self.pool_jobs.len() >= n) { // 都忙着：再起一个
                if (thread.spawn(mem.gpa(), .{}, pool_worker, .{self})) |t| {
                    self.pool_threads.push(self.a, t) catch #panic("io.Evented: out of memory");
                } else |_| {}
            }
            if (self.pool_threads.items.len > 0) { // 一个都起不了时就在这跑
                self.pool_jobs.push_back(self.a, &job) catch #panic("io.Evented: out of memory");
                queued = true;
            }
        }
        if (!queued) {
            start(ctx);
            return;
        }
        self.pool_sem.release(1);
        self.in_flight += 1;
        var w = Wait{ .kind = .uncancelable, .seq = 0, .handle = 0, .op = 0 };
        park_on(fib, &w);
    }

    // 元数据操作（stat 这些没有异步版的）：在协程里交给常驻线程，不卡循环
    fn off_loop(self: *Evented, f: $F, args: $A) #return_type(F) {
        if (self.me() == null) return #call(f, args);
        return run_blocking(self as Io, f, args);
    }

    /// 从别的线程叫醒循环里等着的协程（它已经计进 in_flight、停在 park 上）：Windows 把 op 投进完成端口，
    /// Linux 记进 remote、写 eventfd。叫完就不能再碰 op（协程可能已经接着跑了）
    fn wake_from_thread(self: *Evented, op: *WinOp) void {
        if (builtin.os == .windows) {
            _ = PostQueuedCompletionStatus(self.port, 0, 0, &op.ov);
        } else {
            const fib = op.fiber;
            {
                scope g = self.remote_lock.lock();
                self.remote.push(self.a, fib) catch #panic("io.Evented: out of memory");
            }
            const one: u64 = 1;
            _ = write(self.wake_fd, &one, 8);
        }
    }

    // Linux：建 eventfd、在环里挂上对它的 READ（user_data 是 1，完成时 wait 认得）；在 run 以后第一次用时做（要地址不再变的 wake_buf）
    fn arm_wake(self: *Evented) bool {
        if (self.ring.fd < 0) return false;
        if (self.wake_fd < 0) {
            self.wake_fd = eventfd(0, 0x80000); // EFD_CLOEXEC
            if (self.wake_fd < 0) return false;
        }
        if (!self.wake_armed) {
            self.ring.submit(wake_mark, 22, self.wake_fd, #int_from_ptr(&self.wake_buf), 8, 0, 0); // IORING_OP_READ
            self.wake_armed = true;
        }
        return true;
    }

    // Linux：eventfd 可读了：别的线程叫的协程都放回就绪队列，再把 READ 挂上
    fn drain_remote(self: *Evented) void {
        var wakes: List(RemoteWake) = .{};
        defer wakes.deinit(self.a);
        {
            scope g = self.remote_lock.lock();
            for (self.remote.items) |f| {
                self.in_flight -= 1;
                self.push_ready(f);
            }
            self.remote.clear();
            wakes.append_slice(self.a, self.remote_wakes.items) catch #panic("io.Evented: out of memory");
            self.remote_wakes.clear();
        }
        for (wakes.items) |w| self.futex_wake_local(w.addr, w.all); // 放了锁再叫
        self.wake_armed = false;
        _ = self.arm_wake();
    }

    // ---------------------------------------------------------------- 子进程

    /// Windows：父进程这头的管道是 overlapped 的，接到完成端口、记进文件表（像循环打开的文件一样读写）
    pub fn process_spawn(self: *Evented, cmd: *const Command) ProcessError!Child {
        var c = try spawn_child(cmd, builtin.os == .windows);
        if (builtin.os == .windows) {
            const ends = [3]?File{ c.stdin, c.stdout, c.stderr };
            for (ends) |end| {
                const f = end orelse continue;
                const h = #ptr_from_int(*anyopaque, f.handle as usize);
                var ok = CreateIoCompletionPort(h, self.port, 0, 0) != null;
                if (ok) self.files.put(self.a, f.handle, .{ .pos = 0, .append = false }) catch {
                    ok = false;
                };
                if (!ok) { // 接不上：收拾掉这个子进程
                    for (ends) |x| {
                        if (x) |y| self.close(y);
                    }
                    kill_child(&c);
                    _ = wait_blocking(&c);
                    return error.system_resources;
                }
            }
        }
        return c;
    }

    /// 在协程里：Windows 登记线程池的等待（进程结束时回调把完成包投进完成端口），Linux 把 pidfd 交给 io_uring 等可读；不在协程里、登记不了时阻塞地等
    pub fn process_wait(self: *Evented, c: *Child) u32 {
        const fib = self.me() orelse return wait_blocking(c);
        if (builtin.os == .windows) {
            var pw = ProcWait{ .op = .{ .ov = zero_ov(0), .fiber = fib, .status = 0, .bytes = 0 }, .port = self.port };
            var wh: ?*anyopaque = null;
            if (RegisterWaitForSingleObject(&wh, #ptr_from_int(*anyopaque, c.handle as usize), process_exited, &pw, 0xFFFFFFFF, 0x8) == 0) return wait_blocking(c); // WT_EXECUTEONLYONCE
            self.in_flight += 1;
            var w = Wait{ .kind = .uncancelable, .seq = 0, .handle = 0, .op = 0 };
            park_on(fib, &w);
            _ = UnregisterWaitEx(wh, #ptr_from_int(*anyopaque, 0xFFFFFFFFFFFFFFFF)); // 等回调返回（它已经投过完成包了）
            return finish_windows(c);
        } else {
            if (self.ring.fd < 0) return wait_blocking(c);
            const pidfd = syscall(434, c.handle as i32, 0 as u32) as i32; // pidfd_open（5.3 以后）
            if (pidfd < 0) return wait_blocking(c);
            defer _ = close(pidfd);
            var op = UOp{ .fiber = fib, .res = 0 };
            self.ring.submit(#int_from_ptr(&op), 6, pidfd, 0, 0, 0, 1); // IORING_OP_POLL_ADD，POLLIN：进程结束时 pidfd 可读
            self.in_flight += 1;
            var w = Wait{ .kind = .uncancelable, .seq = 0, .handle = 0, .op = 0 };
            park_on(fib, &w);
            return wait_blocking(c); // 已经结束了：waitpid 马上收掉
        }
    }

    pub fn process_kill(self: *Evented, c: *Child) void {
        _ = self;
        kill_child(c);
    }

    // ---------------------------------------------------------------- 网络

    pub fn tcp_listen(self: *Evented, addr: Address) NetError!Socket {
        const s = try tcp_listen_sync(addr);
        if (builtin.os == .windows) try self.adopt_socket(s, addr.v6);
        return s;
    }

    pub fn tcp_accept(self: *Evented, l: Socket) NetError!Socket {
        const fib = self.me() orelse return tcp_accept_sync(l);
        if (fib.canceled) return error.canceled;
        if (builtin.os == .windows) {
            const v6 = self.socks.get(l.handle) orelse return tcp_accept_sync(l);
            if (self.accept_ex == 0) self.accept_ex = load_ext(l, &wsaid_acceptex);
            if (self.accept_ex == 0) return tcp_accept_sync(l);
            const s = try new_socket(v6);
            var op = WinOp{ .ov = zero_ov(0), .fiber = fib, .status = 0, .bytes = 0 };
            var addrs = #zero([88]u8); // AcceptEx 放两个地址（各 sockaddr_in6 + 16）
            const accept_ex = #ptr_from_int(*fn (u64, u64, usize, u32, u32, u32, ?*u32, *WinOverlapped) i32, self.accept_ex);
            if (accept_ex(l.handle as u64, s.handle as u64, #int_from_ptr(&addrs), 0, 44, 44, null, &op.ov) == 0) {
                const e = WSAGetLastError();
                if (e != 997) { // WSA_IO_PENDING
                    close_sock(s);
                    return net_error_code(e);
                }
            }
            self.wait_op(fib, l.handle as usize, #int_from_ptr(&op.ov));
            if (op.status != 0) {
                const e = if (op.status == 0xC0000120) error.canceled else overlapped_error(l, &op); // STATUS_CANCELLED
                close_sock(s);
                return e;
            }
            var lh: u64 = l.handle as u64;
            _ = win_setsockopt_ev(s.handle as u64, 0xFFFF, 0x700B, &lh, 8); // SOL_SOCKET、SO_UPDATE_ACCEPT_CONTEXT
            set_nodelay(s);
            self.adopt_socket(s, v6) catch |e| {
                close_sock(s);
                return e;
            };
            return s;
        } else {
            if (self.ring.fd < 0) return tcp_accept_sync(l);
            var op = UOp{ .fiber = fib, .res = 0 };
            self.ring.submit(#int_from_ptr(&op), 13, l.handle as i32, 0, 0, 0, 0x80000); // IORING_OP_ACCEPT，accept_flags = SOCK_CLOEXEC
            self.wait_op(fib, 0, #int_from_ptr(&op));
            if (op.res < 0) return if (op.res == -125 or fib.canceled) error.canceled else net_error_code(-op.res); // ECANCELED
            const s = Socket{ .handle = op.res as i64 };
            set_nodelay(s);
            return s;
        }
    }

    pub fn tcp_connect(self: *Evented, addr: Address) NetError!Socket {
        const fib = self.me() orelse return tcp_connect_sync(addr);
        if (fib.canceled) return error.canceled;
        if (builtin.os == .windows) {
            const s = try new_socket(addr.v6);
            errdefer close_sock(s);
            try bind_sock(s, Address{ .v6 = addr.v6, .ip = #zero([16]u8), .port = 0 }); // ConnectEx 要先绑一个地址
            if (self.connect_ex == 0) self.connect_ex = load_ext(s, &wsaid_connectex);
            if (self.connect_ex == 0) return error.net_failed;
            try self.adopt_socket(s, addr.v6);
            errdefer _ = self.socks.remove(s.handle);
            var sa = to_sockaddr(addr);
            var op = WinOp{ .ov = zero_ov(0), .fiber = fib, .status = 0, .bytes = 0 };
            const connect_ex = #ptr_from_int(*fn (u64, *const [28]u8, i32, usize, u32, ?*u32, *WinOverlapped) i32, self.connect_ex);
            if (connect_ex(s.handle as u64, &sa.bytes, sa.len, 0, 0, null, &op.ov) == 0) {
                const e = WSAGetLastError();
                if (e != 997) return net_error_code(e);
            }
            self.wait_op(fib, s.handle as usize, #int_from_ptr(&op.ov));
            if (op.status != 0) return if (op.status == 0xC0000120) error.canceled else overlapped_error(s, &op);
            _ = win_setsockopt_ev(s.handle as u64, 0xFFFF, 0x7010, null, 0); // SO_UPDATE_CONNECT_CONTEXT
            set_nodelay(s);
            return s;
        } else {
            if (self.ring.fd < 0) return tcp_connect_sync(addr);
            const s = try new_socket(addr.v6);
            var sa = to_sockaddr(addr);
            var op = UOp{ .fiber = fib, .res = 0 };
            self.ring.submit(#int_from_ptr(&op), 16, s.handle as i32, #int_from_ptr(&sa.bytes), 0, sa.len as u64, 0); // IORING_OP_CONNECT：off 放地址的长度
            self.wait_op(fib, 0, #int_from_ptr(&op));
            if (op.res < 0) {
                close_sock(s);
                return if (op.res == -125 or fib.canceled) error.canceled else net_error_code(-op.res);
            }
            set_nodelay(s);
            return s;
        }
    }

    pub fn sock_recv(self: *Evented, s: Socket, buf: []u8) NetError!usize {
        return self.sock_rw(s, #int_from_ptr(buf.ptr), buf.len, false);
    }

    pub fn sock_send(self: *Evented, s: Socket, data: []const u8) NetError!usize {
        return self.sock_rw(s, #int_from_ptr(data.ptr), data.len, true);
    }

    pub fn close_socket(self: *Evented, s: Socket) void {
        if (builtin.os == .windows) _ = self.socks.remove(s.handle);
        close_sock(s); // 还在等的操作带着错完成，它们的协程照常醒
    }

    // ---------------------------------------------------------------- 文件监视

    /// Windows：overlapped 地打开目录、接完成端口；Linux：inotify 的 fd（读的时候交给 io_uring）
    pub fn watch_open(self: *Evented, path: []const u8) FsError!i64 {
        if (builtin.os == .windows) {
            const h = try watch_open_path(path, true);
            if (CreateIoCompletionPort(#ptr_from_int(*anyopaque, h as usize), self.port, 0, 0) == null) {
                _ = CloseHandle(#ptr_from_int(*anyopaque, h as usize));
                return error.access_denied;
            }
            return h;
        }
        return watch_open_path(path, false);
    }

    pub fn watch_read(self: *Evented, h: i64, buf: []u8, recursive: bool) FsError!usize {
        if (builtin.os == .windows) {
            const fib = self.me() orelse return watch_read_sync(h, buf, recursive);
            if (fib.canceled) return error.canceled;
            var op = WinOp{ .ov = zero_ov(0), .fiber = fib, .status = 0, .bytes = 0 };
            if (ReadDirectoryChangesW(#ptr_from_int(*anyopaque, h as usize), buf.ptr, #min(buf.len, 0x10000) as u32, if (recursive) 1 else 0, watch_filter, null, &op.ov, null) == 0) return error.read_failed;
            self.wait_op(fib, h as usize, #int_from_ptr(&op.ov));
            if (op.status == 0x10C) return 0; // STATUS_NOTIFY_ENUM_DIR：系统的缓冲满了
            if (op.status == 0xC0000120) return error.canceled;
            if (op.status != 0) return error.read_failed;
            return op.bytes as usize;
        } else {
            return self.uring_or_blocking(File{ .handle = h }, #int_from_ptr(buf.ptr), buf.len, 0xFFFFFFFFFFFFFFFF, false);
        }
    }

    // ---------------------------------------------------------------- 本地套接字（AF_UNIX）

    pub fn local_listen(self: *Evented, path: []const u8) NetError!Socket {
        const s = try local_listen_sync(path);
        if (builtin.os == .windows) {
            self.adopt_socket(s, false) catch |e| {
                close_sock(s);
                return e;
            };
        }
        return s;
    }

    /// Windows：AcceptEx（不支持时交给常驻线程做阻塞的 accept）；Linux：io_uring 的 ACCEPT
    pub fn local_accept(self: *Evented, l: Socket) NetError!Socket {
        const fib = self.me() orelse return local_accept_sync(l);
        if (fib.canceled) return error.canceled;
        if (builtin.os == .windows) {
            if (!self.socks.contains(l.handle)) return self.off_loop(local_accept_sync, .{l});
            if (self.accept_ex == 0) self.accept_ex = load_ext(l, &wsaid_acceptex);
            if (self.accept_ex == 0) return self.off_loop(local_accept_sync, .{l});
            const s = try new_local_socket();
            var op = WinOp{ .ov = zero_ov(0), .fiber = fib, .status = 0, .bytes = 0 };
            var addrs = #zero([256]u8); // 两个地址（各 sockaddr_un + 16）
            const accept_ex = #ptr_from_int(*fn (u64, u64, usize, u32, u32, u32, ?*u32, *WinOverlapped) i32, self.accept_ex);
            if (accept_ex(l.handle as u64, s.handle as u64, #int_from_ptr(&addrs), 0, 126, 126, null, &op.ov) == 0) {
                const e = WSAGetLastError();
                if (e != 997) {
                    close_sock(s);
                    if (e == 10045 or e == 10022) return self.off_loop(local_accept_sync, .{l}); // WSAEOPNOTSUPP / WSAEINVAL
                    return net_error_code(e);
                }
            }
            self.wait_op(fib, l.handle as usize, #int_from_ptr(&op.ov));
            if (op.status != 0) {
                const e = if (op.status == 0xC0000120) error.canceled else overlapped_error(l, &op);
                close_sock(s);
                return e;
            }
            var lh: u64 = l.handle as u64;
            _ = win_setsockopt_ev(s.handle as u64, 0xFFFF, 0x700B, &lh, 8); // SO_UPDATE_ACCEPT_CONTEXT
            self.adopt_socket(s, false) catch |e| {
                close_sock(s);
                return e;
            };
            return s;
        } else {
            if (self.ring.fd < 0) return local_accept_sync(l);
            var op = UOp{ .fiber = fib, .res = 0 };
            self.ring.submit(#int_from_ptr(&op), 13, l.handle as i32, 0, 0, 0, 0x80000); // IORING_OP_ACCEPT，SOCK_CLOEXEC
            self.wait_op(fib, 0, #int_from_ptr(&op));
            if (op.res < 0) return if (op.res == -125 or fib.canceled) error.canceled else net_error_code(-op.res);
            return Socket{ .handle = op.res as i64 };
        }
    }

    /// Windows：本地的连接马上有结果（ConnectEx 不支持 AF_UNIX），交给常驻线程连、再接完成端口；Linux：io_uring 的 CONNECT
    pub fn local_connect(self: *Evented, path: []const u8) NetError!Socket {
        const fib = self.me() orelse return local_connect_sync(path);
        if (fib.canceled) return error.canceled;
        if (builtin.os == .windows) {
            const s = try self.off_loop(local_connect_sync, .{path});
            self.adopt_socket(s, false) catch |e| {
                close_sock(s);
                return e;
            };
            return s;
        } else {
            if (self.ring.fd < 0) return local_connect_sync(path);
            var u = try unix_sockaddr(path);
            const s = try new_local_socket();
            var op = UOp{ .fiber = fib, .res = 0 };
            self.ring.submit(#int_from_ptr(&op), 16, s.handle as i32, #int_from_ptr(&u.bytes), 0, u.len as u64, 0); // IORING_OP_CONNECT
            self.wait_op(fib, 0, #int_from_ptr(&op));
            if (op.res < 0) {
                close_sock(s);
                return if (op.res == -125 or fib.canceled) error.canceled else net_error_code(-op.res);
            }
            return s;
        }
    }

    pub fn udp_bind(self: *Evented, addr: Address) NetError!Socket {
        const s = try udp_bind_sync(addr);
        if (builtin.os == .windows) {
            self.adopt_socket(s, addr.v6) catch |e| {
                close_sock(s);
                return e;
            };
        }
        return s;
    }

    /// Windows：overlapped 的 WSASendTo；Linux：io_uring 的 SENDMSG
    pub fn udp_send_to(self: *Evented, s: Socket, data: []const u8, to: Address) NetError!usize {
        const fib = self.me() orelse return send_to_sync(s, data, to);
        if (fib.canceled) return error.canceled;
        var sa = to_sockaddr(to);
        if (builtin.os == .windows) {
            if (!self.socks.contains(s.handle)) return send_to_sync(s, data, to);
            var wb = WsaBuf{ .len = #min(data.len, 0x40000000) as u32, .buf = #int_from_ptr(data.ptr) };
            var op = WinOp{ .ov = zero_ov(0), .fiber = fib, .status = 0, .bytes = 0 };
            if (WSASendTo(s.handle as u64, &wb, 1, null, 0, &sa.bytes, sa.len, &op.ov, null) != 0) {
                const e = WSAGetLastError();
                if (e != 997) return net_error_code(e);
            }
            self.wait_op(fib, s.handle as usize, #int_from_ptr(&op.ov));
            if (op.status != 0) return if (op.status == 0xC0000120) error.canceled else overlapped_error(s, &op);
            return op.bytes as usize;
        } else {
            if (self.ring.fd < 0) return send_to_sync(s, data, to);
            var iov = Iovec{ .base = #int_from_ptr(data.ptr), .len = data.len };
            var msg = #zero(MsgHdr);
            msg.name = #int_from_ptr(&sa.bytes);
            msg.namelen = sa.len as u32;
            msg.iov = #int_from_ptr(&iov);
            msg.iovlen = 1;
            var op = UOp{ .fiber = fib, .res = 0 };
            self.ring.submit(#int_from_ptr(&op), 9, s.handle as i32, #int_from_ptr(&msg), 1, 0, 0); // IORING_OP_SENDMSG
            self.wait_op(fib, 0, #int_from_ptr(&op));
            if (op.res < 0) return if (op.res == -125 or fib.canceled) error.canceled else net_error_code(-op.res);
            return op.res as usize;
        }
    }

    /// Windows：overlapped 的 WSARecvFrom（发来的地址写在这个协程的栈上，等到完成才离开）；Linux：io_uring 的 RECVMSG
    pub fn udp_recv_from(self: *Evented, s: Socket, buf: []u8) NetError!Datagram {
        const fib = self.me() orelse return recv_from_sync(s, buf);
        if (fib.canceled) return error.canceled;
        var from = #zero([28]u8);
        const unknown = Address.ip4(0, 0, 0, 0, 0);
        if (builtin.os == .windows) {
            if (!self.socks.contains(s.handle)) return recv_from_sync(s, buf);
            var wb = WsaBuf{ .len = #min(buf.len, 0x40000000) as u32, .buf = #int_from_ptr(buf.ptr) };
            var flags: u32 = 0;
            var from_len: i32 = 28;
            var op = WinOp{ .ov = zero_ov(0), .fiber = fib, .status = 0, .bytes = 0 };
            if (WSARecvFrom(s.handle as u64, &wb, 1, null, &flags, &from, &from_len, &op.ov, null) != 0) {
                const e = WSAGetLastError();
                if (e != 997 and e != 10040) return net_error_code(e); // WSA_IO_PENDING、WSAEMSGSIZE（完成包照样来）
            }
            self.wait_op(fib, s.handle as usize, #int_from_ptr(&op.ov));
            if (op.status == 0x80000005) return Datagram{ .len = wb.len as usize, .from = sockaddr_address(&from) orelse unknown }; // STATUS_BUFFER_OVERFLOW：截断了
            if (op.status != 0) return if (op.status == 0xC0000120) error.canceled else overlapped_error(s, &op);
            return Datagram{ .len = op.bytes as usize, .from = sockaddr_address(&from) orelse unknown };
        } else {
            if (self.ring.fd < 0) return recv_from_sync(s, buf);
            var iov = Iovec{ .base = #int_from_ptr(buf.ptr), .len = buf.len };
            var msg = #zero(MsgHdr);
            msg.name = #int_from_ptr(&from);
            msg.namelen = 28;
            msg.iov = #int_from_ptr(&iov);
            msg.iovlen = 1;
            var op = UOp{ .fiber = fib, .res = 0 };
            self.ring.submit(#int_from_ptr(&op), 10, s.handle as i32, #int_from_ptr(&msg), 1, 0, 0); // IORING_OP_RECVMSG
            self.wait_op(fib, 0, #int_from_ptr(&op));
            if (op.res < 0) return if (op.res == -125 or fib.canceled) error.canceled else net_error_code(-op.res);
            return Datagram{ .len = op.res as usize, .from = sockaddr_address(&from) orelse unknown };
        }
    }

    // Windows：套接字接到完成端口上、记下
    fn adopt_socket(self: *Evented, s: Socket, v6: bool) NetError!void {
        if (CreateIoCompletionPort(#ptr_from_int(*anyopaque, s.handle as usize), self.port, 0, 0) == null) return error.system_resources;
        self.socks.put(self.a, s.handle, v6) catch return error.system_resources;
    }

    // 收发：Windows 是 overlapped 的 WSARecv / WSASend，Linux 是 io_uring 的 RECV / SEND（MSG_NOSIGNAL）；不在协程里、不是循环建的直接做
    fn sock_rw(self: *Evented, s: Socket, addr: usize, len: usize, is_send: bool) NetError!usize {
        const buf = #ptr_from_int([*]u8, addr)[0..len];
        const in_fiber = self.me();
        if (in_fiber == null) {
            if (is_send) return send_sync(s, buf);
            return recv_sync(s, buf);
        }
        const fib = in_fiber.?;
        if (fib.canceled) return error.canceled;
        if (builtin.os == .windows) {
            if (!self.socks.contains(s.handle)) {
                if (is_send) return send_sync(s, buf);
                return recv_sync(s, buf);
            }
            var wb = WsaBuf{ .len = #min(len, 0x40000000) as u32, .buf = addr };
            var flags: u32 = 0;
            var op = WinOp{ .ov = zero_ov(0), .fiber = fib, .status = 0, .bytes = 0 };
            const r = if (is_send) WSASend(s.handle as u64, &wb, 1, null, 0, &op.ov, null) else WSARecv(s.handle as u64, &wb, 1, null, &flags, &op.ov, null);
            if (r != 0) {
                const e = WSAGetLastError();
                if (e != 997) return net_error_code(e);
            }
            self.wait_op(fib, s.handle as usize, #int_from_ptr(&op.ov));
            if (op.status != 0) return if (op.status == 0xC0000120) error.canceled else overlapped_error(s, &op);
            return op.bytes as usize;
        } else {
            if (self.ring.fd < 0) {
                if (is_send) return send_sync(s, buf);
                return recv_sync(s, buf);
            }
            var op = UOp{ .fiber = fib, .res = 0 };
            self.ring.submit(#int_from_ptr(&op), if (is_send) 26 else 27, s.handle as i32, addr, #min(len, 0x7FFFF000) as u32, 0, if (is_send) 0x4000 else 0); // IORING_OP_SEND / RECV
            self.wait_op(fib, 0, #int_from_ptr(&op));
            if (op.res < 0) return if (op.res == -125 or fib.canceled) error.canceled else net_error_code(-op.res);
            return op.res as usize;
        }
    }

    // ---------------------------------------------------------------- 读写怎么交给系统

    // Windows：overlapped 的 ReadFile / WriteFile 交给完成端口，等它的完成包（同步做完的也照样有一个）。
    // 缓冲给地址（读写共用，写的那边是 const 的）
    fn win_rw(self: *Evented, f: File, addr: usize, len: usize, offset: u64, is_write: bool) FsError!usize {
        const fib = self.me() orelse #panic("io.Evented: a file the loop opened was read or written outside its coroutines");
        if (fib.canceled) return error.canceled;
        var op = WinOp{ .ov = .{ .internal = 0, .internal_high = 0, .offset = #trunc(u32, offset), .offset_high = #trunc(u32, offset >> 32), .event = null }, .fiber = fib, .status = 0, .bytes = 0 };
        const h = #ptr_from_int(*anyopaque, f.handle as usize);
        const n = #min(len, 0x40000000) as u32;
        const ok = if (is_write) WriteFileEx(h, addr, n, null, &op.ov) else ReadFileEx(h, addr, n, null, &op.ov);
        if (ok == 0) {
            const e = GetLastError();
            if ((e == 38 or e == 109) and !is_write) return 0; // ERROR_HANDLE_EOF、ERROR_BROKEN_PIPE（管道的另一头关了）
            if (e != 997) { // ERROR_IO_PENDING
                if (e == 112) return error.no_space;
                return if (is_write) error.write_failed else error.read_failed;
            }
        }
        self.wait_op(fib, f.handle as usize, #int_from_ptr(&op.ov));
        if (op.status == 0) return op.bytes as usize;
        if (op.status == 0xC0000120) return error.canceled; // STATUS_CANCELLED
        if (op.status == 0xC0000011 or (op.status == 0xC000014B and !is_write)) return 0; // STATUS_END_OF_FILE、STATUS_PIPE_BROKEN
        if (op.status == 0xC000007F) return error.no_space; // STATUS_DISK_FULL
        return if (is_write) error.write_failed else error.read_failed;
    }

    // Linux：在协程里、有 io_uring 时提交给它（offset 是 -1：用文件自己的位置）；不然直接做
    fn uring_or_blocking(self: *Evented, f: File, addr: usize, len: usize, offset: u64, is_write: bool) FsError!usize {
        if (self.ring.fd >= 0) {
            if (self.me()) |fib| {
                if (fib.canceled) return error.canceled;
                var op = UOp{ .fiber = fib, .res = 0 };
                self.ring.submit(#int_from_ptr(&op), if (is_write) 23 else 22, f.handle as i32, addr, #min(len, 0x7FFFF000) as u32, offset, 0); // IORING_OP_WRITE / READ
                self.wait_op(fib, 0, #int_from_ptr(&op));
                if (op.res >= 0) return op.res as usize;
                if (op.res == -125 or fib.canceled) return error.canceled;
                if (-op.res == 28) return error.no_space; // ENOSPC
                return if (is_write) error.write_failed else error.read_failed;
            }
        }
        var b: Blocking = .{};
        const buf = #ptr_from_int([*]u8, addr)[0..len];
        if (offset == 0xFFFFFFFFFFFFFFFF) {
            if (is_write) return b.write(f, buf);
            return b.read(f, buf);
        }
        if (is_write) return b.write_at(f, buf, offset);
        return b.read_at(f, buf, offset);
    }
};

// ---------------------------------------------------------------- Windows：IOCP

// OVERLAPPED 在最前面：完成包里给的 OVERLAPPED 指针就是这一块
const WinOverlapped = struct { internal: u64, internal_high: u64, offset: u32, offset_high: u32, event: ?*anyopaque };
const WinOp = struct { ov: WinOverlapped, fiber: *co.Fiber, status: u32, bytes: u32 };
const OverlappedEntry = struct { key: usize, overlapped: ?*WinOverlapped, internal: usize, bytes: u32 };

// 交给另一个线程跑的一件事（在等它的协程的栈上）：op 在最前面，Windows 投进完成端口的就是它
const Remote = struct { op: WinOp, start: *fn (?*anyopaque) void, ctx: ?*anyopaque, ev: *Evented };

const pool_max: usize = 4;

// 别的线程请循环的线程叫的 futex；Windows 上这种完成包的 key（别的都是 0）
const RemoteWake = struct { addr: *const u32, all: bool };
const wake_key: usize = 1;

// 常驻线程：等活、跑、叫醒等它的协程；deinit 时退出
fn pool_worker(ev: *Evented) void {
    while (true) {
        ev.pool_sem.acquire();
        var job: *Remote = undefined;
        {
            scope g = ev.pool_lock.lock();
            if (ev.pool_stop) return;
            job = ev.pool_jobs.pop_front() orelse continue;
            ev.pool_busy += 1;
        }
        job.start(job.ctx);
        {
            scope g = ev.pool_lock.lock();
            ev.pool_busy -= 1;
        }
        ev.wake_from_thread(&job.op); // 之后不再碰 job（在协程的栈上，协程可能已经接着跑了）
    }
}

// Linux：挂在环里的 eventfd 的 READ 的 user_data（UOp 的地址至少按 4 对齐，取消请求是 0）
const wake_mark: usize = 1;

// 等子进程结束：线程池的回调把 op 作为完成包投进完成端口（op 在最前面：完成包里的 OVERLAPPED 指针就是它）
const ProcWait = struct { op: WinOp, port: ?*anyopaque };

// 在线程池的线程上跑（C 的约定）：只投一个完成包，别的都在循环的线程上做
fn process_exited(ctx: ?*anyopaque, timed_out: u8) void {
    _ = timed_out;
    const pw = ctx.? as *ProcWait;
    _ = PostQueuedCompletionStatus(pw.port, 0, 0, &pw.op.ov);
}

fn zero_ov(offset: u64) WinOverlapped {
    return .{ .internal = 0, .internal_high = 0, .offset = #trunc(u32, offset), .offset_high = #trunc(u32, offset >> 32), .event = null };
}

// 套接字的 overlapped 操作带着错完成：经 WSAGetOverlappedResult 拿 WSA 的错误号
fn overlapped_error(s: Socket, op: *WinOp) NetError {
    var bytes: u32 = 0;
    var flags: u32 = 0;
    if (WSAGetOverlappedResult(s.handle as u64, &op.ov, &bytes, 0, &flags) != 0) return error.net_failed;
    return net_error_code(WSAGetLastError());
}

// AcceptEx / ConnectEx 不在 ws2_32 里直接导出：经 WSAIoctl(SIO_GET_EXTENSION_FUNCTION_POINTER) 拿地址
const Guid = struct { a: u32, b: u16, c: u16, d: [8]u8 };
const wsaid_acceptex = Guid{ .a = 0xb5367df1, .b = 0xcbac, .c = 0x11cf, .d = .{ 0x95, 0xca, 0x00, 0x80, 0x5f, 0x48, 0xa1, 0x92 } };
const wsaid_connectex = Guid{ .a = 0x25a207b9, .b = 0xddf3, .c = 0x4660, .d = .{ 0x8e, 0xe9, 0x76, 0xe5, 0x8c, 0x74, 0x06, 0x3e } };

fn load_ext(s: Socket, id: *const Guid) usize {
    var out: usize = 0;
    var bytes: u32 = 0;
    if (WSAIoctl(s.handle as u64, 0xC8000006, id, 16, &out, 8, &bytes, null, null) != 0) return 0;
    return out;
}

const WsaBuf = struct { len: u32, buf: usize };

extern fn WSASendTo(s: u64, bufs: *WsaBuf, n: u32, bytes: ?*u32, flags: u32, to: *const [28]u8, to_len: i32, ov: *WinOverlapped, done: ?*anyopaque) i32;
extern fn WSARecvFrom(s: u64, bufs: *WsaBuf, n: u32, bytes: ?*u32, flags: *u32, from: *[28]u8, from_len: *i32, ov: *WinOverlapped, done: ?*anyopaque) i32;
extern fn WSAIoctl(s: u64, code: u32, input: *const Guid, in_len: u32, output: *usize, out_len: u32, bytes: *u32, ov: ?*WinOverlapped, done: ?*anyopaque) i32;
extern fn WSARecv(s: u64, bufs: *WsaBuf, n: u32, bytes: ?*u32, flags: *u32, ov: *WinOverlapped, done: ?*anyopaque) i32;
extern fn WSASend(s: u64, bufs: *WsaBuf, n: u32, bytes: ?*u32, flags: u32, ov: *WinOverlapped, done: ?*anyopaque) i32;
extern fn WSAGetOverlappedResult(s: u64, ov: *WinOverlapped, bytes: *u32, wait: i32, flags: *u32) i32;
extern fn WSAGetLastError() i32;
@link_name("setsockopt") extern fn win_setsockopt_ev(s: u64, level: i32, name: i32, val: ?*const anyopaque, len: i32) i32;
extern fn CreateIoCompletionPort(h: ?*anyopaque, port: ?*anyopaque, key: usize, threads: u32) ?*anyopaque;
extern fn CancelIoEx(h: ?*anyopaque, ov: ?*WinOverlapped) i32;
extern fn ReadDirectoryChangesW(h: ?*anyopaque, buf: [*]u8, len: u32, subtree: i32, filter: u32, got: ?*u32, ov: *WinOverlapped, routine: ?*anyopaque) i32;
extern fn RegisterWaitForSingleObject(wait: *?*anyopaque, h: ?*anyopaque, callback: *fn (?*anyopaque, u8) void, ctx: ?*anyopaque, ms: u32, flags: u32) i32;
extern fn UnregisterWaitEx(wait: ?*anyopaque, done: ?*anyopaque) i32;
extern fn PostQueuedCompletionStatus(port: ?*anyopaque, bytes: u32, key: usize, ov: ?*WinOverlapped) i32;
extern fn GetQueuedCompletionStatusEx(port: ?*anyopaque, entries: [*]OverlappedEntry, n: u32, removed: *u32, ms: u32, alertable: i32) i32;
extern fn CloseHandle(h: ?*anyopaque) i32;
extern fn GetLastError() u32;
// 同 fs.bsl 的 ReadFile / WriteFile，换了参数类型（OVERLAPPED 是这里的，读到几个不要）
@link_name("ReadFile") extern fn ReadFileEx(h: ?*anyopaque, buf: usize, n: u32, got: ?*u32, ov: *WinOverlapped) i32;
@link_name("WriteFile") extern fn WriteFileEx(h: ?*anyopaque, data: usize, n: u32, put: ?*u32, ov: *WinOverlapped) i32;

// ---------------------------------------------------------------- Linux：io_uring（直接用系统调用，不靠 liburing）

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
const SqOffsets = struct { head: u32, tail: u32, ring_mask: u32, ring_entries: u32, flags: u32, dropped: u32, array: u32, resv1: u32, user_addr: u64 };
const CqOffsets = struct { head: u32, tail: u32, ring_mask: u32, ring_entries: u32, overflow: u32, cqes: u32, flags: u32, resv1: u32, user_addr: u64 };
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
const KTimespec = struct { sec: i64, nsec: i64 };
const UOp = struct { fiber: *co.Fiber, res: i32 };
const Iovec = struct { base: usize, len: usize };
const MsgHdr = struct { name: usize, namelen: u32, iov: usize, iovlen: usize, control: usize, controllen: usize, flags: i32 }; // struct msghdr（56 字节）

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
        if (builtin.os == .windows) return none();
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
        const ring = mmap(null, ring_size, 3, 0x8001, fd, 0); // PROT_READ | PROT_WRITE、MAP_SHARED | MAP_POPULATE、IORING_OFF_SQ_RING
        if (ring == 0xFFFFFFFFFFFFFFFF) { // MAP_FAILED
            _ = close(fd);
            return none();
        }
        const sqes_size = (p.sq_entries as usize) * 64;
        const sqes = mmap(null, sqes_size, 3, 0x8001, fd, 0x10000000); // IORING_OFF_SQES
        if (sqes == 0xFFFFFFFFFFFFFFFF) {
            _ = munmap(ring, ring_size);
            _ = close(fd);
            return none();
        }
        var u = Uring{
            .fd = fd,
            .ring = ring,
            .ring_size = ring_size,
            .sqes = sqes,
            .sqes_size = sqes_size,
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
        _ = munmap(self.sqes, self.sqes_size);
        _ = munmap(self.ring, self.ring_size);
        _ = close(self.fd);
        self.fd = -1;
    }

    fn word(self: *const Uring, off: u32) *u32 {
        return #ptr_from_int(*u32, self.ring + (off as usize));
    }

    // 填一个 SQE（交给内核留到下次 wait 一起）；环满了先交一次。user 是完成时认它用的（UOp 的地址；取消请求是 0）、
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

    // 交上攒着的 SQE、等至少一个完成（最多 timeout 纳秒），完成的协程放回就绪队列
    fn wait(self: *Uring, ev: *Evented, timeout: ?u64) void {
        var ts = KTimespec{ .sec = 0, .nsec = 0 };
        var arg = GetEventsArg{ .sigmask = 0, .sigmask_sz = 8, .pad = 0, .ts = 0 };
        if (timeout) |t| {
            ts.sec = (t / 1000000000) as i64;
            ts.nsec = (t % 1000000000) as i64;
            arg.ts = #int_from_ptr(&ts) as u64;
        }
        const r = syscall(426, self.fd, self.unsubmitted, 1 as u32, (1 | 8) as u32, &arg, 24 as usize); // GETEVENTS | EXT_ARG
        if (r >= 0) {
            self.unsubmitted -= #min(r as u32, self.unsubmitted);
        } else {
            const e = errno();
            if (e != 62 and e != 4 and e != 16) #panic("io.Evented: io_uring_enter failed"); // ETIME、EINTR、EBUSY
        }
        var head = self.word(self.cq_off.head).*;
        const tail = #atomic_load(self.word(self.cq_off.tail), .acquire);
        while (head != tail) : (head +%= 1) {
            const cqe = #ptr_from_int(*Cqe, self.ring + (self.cq_off.cqes as usize) + ((head & self.cq_mask) as usize) * 16);
            if (cqe.user_data == 0) continue; // 取消请求自己的完成（被取消的那个另有一个）
            if (cqe.user_data == wake_mark) { // 别的线程写了 eventfd
                ev.drain_remote();
                continue;
            }
            const op = #ptr_from_int(*UOp, cqe.user_data as usize);
            op.res = cqe.res;
            ev.in_flight -= 1;
            ev.push_ready(op.fiber);
        }
        #atomic_store(self.word(self.cq_off.head), head, .release);
    }
};

extern fn syscall(n: i64, ...) i64;
extern fn mmap(addr: ?*anyopaque, len: usize, prot: i32, flags: i32, fd: i32, off: i64) usize; // 地址当整数：MAP_FAILED 是 -1
extern fn munmap(addr: usize, len: usize) i32;
extern fn close(fd: i32) i32;
extern fn eventfd(initval: u32, flags: i32) i32;
extern fn write(fd: i32, data: *const u64, n: usize) isize;

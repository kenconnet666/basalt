//*
钩子（std.md 第 9 节）：给直接调的 C / C++ 库的 C 函数——分配、锁、线程、任务、日志——背后就是 std 本身
（同一个通用分配器、同一个任务池、同一套锁），库用它们自己留的钩子接上来，整个进程不会几套分配器、几个线程池抢 CPU。
包的 package.jsonc 写 "c": { "hooks": true } 时编译器把这个模块编进来，export 的函数写进 basalt-out/include/basalt_std.h
（std 的类型在生成的头文件里叫 bs_ 加名字：bs_Allocator、bs_Mutex……），C++ 的适配器 basalt_std.hpp、
换全局 new / delete 的 basalt_new_delete.hpp 放在旁边。

    #include "basalt_std.h"
    void *p = bs_c_malloc(64); bs_c_free(p);         // malloc 那种签名的（库只能全局换的）
    static bs_Mutex m;                                // 全 0 就能用，能直接放进 C / C++ 的结构体
    bs_mutex_lock(&m); /* … */ bs_mutex_unlock(&m);
    bs_tasks_parallel_for(bs_tasks_default(), n, 256, body, ctx);

边界：bs_c_* 的对齐最多 4096；任务、线程的函数是 C 的函数指针，里面不许抛 C++ 异常（适配器都是 noexcept）。
断言、错误追踪、Tracy 区段是宏，在 basalt_hooks.h 里（basalt_std.h 末尾 include 它）：BS_C_ASSERT(cond)、
BS_ERR_TRACE_BEGIN() / BS_ERR_TRACE()、BS_ZONE("名字")。
还没做：printf 式的 C 日志宏（C 这边先自己格式化好再调 bs_log；C++ 的 bs::log 带格式化）。
*//
import builtin;
import std.core.c;
import std.core.io;
import std.core.diag.log;
import std.core.mem;
import std.core.concurrent.sync;
import std.core.concurrent.tasks;
import std.core.concurrent.thread;

// ---------------------------------------------------------------- 分配

// 进程的通用分配器（mem.gpa()）
export fn bs_gpa() mem.Allocator {
    return mem.gpa();
}

export fn bs_alloc(a: mem.Allocator, size: usize, align: usize) ?[*]u8 {
    return a.alloc(size, align);
}

export fn bs_resize(a: mem.Allocator, p: [*]u8, old: usize, new: usize, align: usize) bool {
    return a.resize(p, old, new, align);
}

export fn bs_free(a: mem.Allocator, p: [*]u8, size: usize, align: usize) void {
    a.free(p, size, align);
}

// malloc 那种签名（free 不给大小）：块前放 16 字节的头，记整块多大、用户指针离整块的开头多远；走通用分配器（按 16 对齐要）
const Head = struct { size: usize, offset: usize };
const head: usize = 16;

fn c_alloc(size: usize, align: usize) ?*anyopaque {
    if (align > 4096 or (align & (align - 1)) != 0) return null;
    const al = #max(align, head);
    const total = #checked_add(size, al) orelse return null; // 对齐的指针前面至少留得下头
    const raw = mem.gpa().alloc(total, head) orelse return null;
    const base = #int_from_ptr(raw);
    const user = (base + head + al - 1) & ~(al - 1);
    const h = #ptr_from_int(*Head, user - head);
    h.* = .{ .size = total, .offset = user - base };
    return #ptr_from_int(*anyopaque, user);
}

fn c_head(p: *anyopaque) *Head {
    return #ptr_from_int(*Head, #int_from_ptr(p) - head);
}

export fn bs_c_malloc(size: usize) ?*anyopaque {
    return c_alloc(size, head);
}

export fn bs_c_calloc(n: usize, size: usize) ?*anyopaque {
    const total = #checked_mul(n, size) orelse return null;
    const p = c_alloc(total, head) orelse return null;
    mem.set(#ptr_from_int([*]u8, #int_from_ptr(p))[0..total], 0);
    return p;
}

export fn bs_c_free(p: ?*anyopaque) void {
    const u = p orelse return;
    const h = c_head(u);
    mem.gpa().free(#ptr_from_int([*]u8, #int_from_ptr(u) - h.offset), h.size, head);
}

// realloc(p, n)：放得下就原地（变小也原地），不然另要一块、拷过去；n 为 0 时放掉、给 null（同 glibc）
export fn bs_c_realloc(p: ?*anyopaque, size: usize) ?*anyopaque {
    const u = p orelse return c_alloc(size, head);
    if (size == 0) {
        bs_c_free(u);
        return null;
    }
    const h = c_head(u);
    const room = h.size - h.offset;
    if (size <= room) return u;
    const n = c_alloc(size, head) orelse return null;
    const src = #ptr_from_int([*]const u8, #int_from_ptr(u));
    mem.copy(#ptr_from_int([*]u8, #int_from_ptr(n))[0..size], src[0..room]);
    bs_c_free(u);
    return n;
}

// C11 的 aligned_alloc(align, size)：align 是 2 的幂、最多 4096，不然给 null
export fn bs_c_aligned_alloc(align: usize, size: usize) ?*anyopaque {
    return c_alloc(size, align);
}

export fn bs_c_aligned_free(p: ?*anyopaque) void {
    bs_c_free(p);
}

// ---------------------------------------------------------------- 锁（就是 std.core.sync 的，全 0 能用）

export fn bs_mutex_lock(m: *sync.Mutex) void {
    _ = m.lock(); // 守卫不要：C 那边配对调 bs_mutex_unlock
}

export fn bs_mutex_trylock(m: *sync.Mutex) bool {
    return m.try_lock() != null;
}

export fn bs_mutex_unlock(m: *sync.Mutex) void {
    m.unlock();
}

// 放开 m、睡到 signal / broadcast，再拿回 m（可能假醒：调用方自己再查条件）
export fn bs_cond_wait(cv: *sync.Condition, m: *sync.Mutex) void {
    _ = cv.wait_raw(m, null);
}

// 同 bs_cond_wait，最多等 ns 纳秒；超时给 false
export fn bs_cond_timedwait(cv: *sync.Condition, m: *sync.Mutex, ns: u64) bool {
    return cv.wait_raw(m, ns);
}

export fn bs_cond_signal(cv: *sync.Condition) void {
    cv.signal();
}

export fn bs_cond_broadcast(cv: *sync.Condition) void {
    cv.broadcast();
}

export fn bs_rwlock_lock(l: *sync.RwLock) void {
    _ = l.write();
}

export fn bs_rwlock_trylock(l: *sync.RwLock) bool {
    return l.try_write() != null;
}

export fn bs_rwlock_unlock(l: *sync.RwLock) void {
    var g = sync.RwLock.WriteGuard{ .l = l };
    g.deinit();
}

export fn bs_rwlock_lock_shared(l: *sync.RwLock) void {
    _ = l.read();
}

export fn bs_rwlock_trylock_shared(l: *sync.RwLock) bool {
    return l.try_read() != null;
}

export fn bs_rwlock_unlock_shared(l: *sync.RwLock) void {
    var g = sync.RwLock.ReadGuard{ .l = l };
    g.deinit();
}

// ---------------------------------------------------------------- 线程

fn call_c(f: *fn (?*anyopaque) void, ctx: ?*anyopaque) void {
    f(ctx);
}

// 起一个线程跑 f(ctx)（name 可以是 null）；给的句柄交给 bs_thread_join，起不来给 null
export fn bs_thread_spawn(name: ?[*:0]const u8, f: *fn (?*anyopaque) void, ctx: ?*anyopaque) ?*anyopaque {
    const a = mem.gpa();
    const t = mem.create(a, thread.Thread(void)) catch return null;
    const n: []const u8 = if (name) |z| c.span(z) else "";
    if (thread.spawn(a, .{ .name = n }, call_c, .{ f, ctx })) |th| {
        t.* = th;
        return t;
    } else |_| {
        mem.destroy(a, t);
        return null;
    }
}

// 等它做完、放掉句柄
export fn bs_thread_join(h: *anyopaque) void {
    const t = h as *thread.Thread(void);
    t.join();
    mem.destroy(mem.gpa(), t);
}

// C 库自己开的线程第一次进 basalt 时调（name 可以是 null）：装上 std.core.thread 的线程开头有的东西
// （Linux 上处理栈溢出用的备用栈、调试器和 Tracy 里的名字）；同一个线程调几次没事
export fn bs_thread_attach(name: ?[*:0]const u8) void {
    bs_thread_init();
    if (name) |n| thread.set_current_name(c.span(n));
}

// 那样的线程结束前调：放掉 attach 装的，通用分配器里这个线程的页交出去
export fn bs_thread_leave() void {
    mem.gpa_thread_exit();
    bs_thread_exit();
}

extern fn bs_thread_init() void;
extern fn bs_thread_exit() void;

// ---------------------------------------------------------------- IO（std.md 第 9.1 节）

//*
在 C 里用 basalt 的 Io：在事件版的循环（它的有栈协程）里调时，等的时候让出协程（有栈协程上跑的 C 代码不用改结构），
别处阻塞。出错时返回负的错误编号（-BS_ERR_名字，basalt_std.h 里有）；文件句柄是 Windows 的 HANDLE、Linux 的 fd
*//

// 当前线程上的 Io：在事件版的循环里是它，别处是阻塞版
export fn bs_io_current() io.Io {
    return io.current();
}

// 打开：flags 是 1 读、2 写、4 没有就建、8 打开时清空、16 写都接在末尾
export fn bs_io_open(fs: io.Io, path: [*:0]const u8, flags: u32) i64 {
    const f = fs.open(c.span(path), .{ .read = flags & 1 != 0, .write = flags & 2 != 0, .create = flags & 4 != 0, .truncate = flags & 8 != 0, .append = flags & 16 != 0 }) catch |e| return -(#error_code(e) as i64);
    return f.handle;
}

export fn bs_io_read(fs: io.Io, h: i64, buf: [*]u8, len: usize) i64 {
    const n = fs.read(io.File{ .handle = h }, buf[0..len]) catch |e| return -(#error_code(e) as i64);
    return n as i64;
}

export fn bs_io_write(fs: io.Io, h: i64, data: [*]const u8, len: usize) i64 {
    const n = fs.write(io.File{ .handle = h }, data[0..len]) catch |e| return -(#error_code(e) as i64);
    return n as i64;
}

export fn bs_io_close(fs: io.Io, h: i64) void {
    fs.close(io.File{ .handle = h });
}

// 睡 ns 纳秒；被取消返回 -BS_ERR_canceled
export fn bs_io_sleep(fs: io.Io, ns: u64) i64 {
    fs.sleep(.{ .ns = ns }) catch |e| return -(#error_code(e) as i64);
    return 0;
}

//*
等一个套接字 / fd 可读可写（events 同 poll 的 POLLIN / POLLOUT 这些，超时 timeout_ms，-1 一直等），返回发生了的 events（0 是超时，负的是出错）。
事件版交给常驻线程用系统的 poll / WSAPoll 等（等的协程让出，不卡循环）；libcurl 的 multi socket、c-ares、libpq 的异步接口接它
*//
export fn bs_io_poll(fs: io.Io, fd: i64, events: i16, timeout_ms: i32) i32 {
    return io.run_blocking(fs, poll_one, .{ fd, events, timeout_ms });
}

fn poll_one(fd: i64, events: i16, timeout_ms: i32) i32 {
    if (builtin.os == .windows) {
        var p = WinPollFd{ .fd = fd as u64, .events = events, .revents = 0 };
        const r = WSAPoll(&p, 1, timeout_ms);
        if (r < 0) return -1;
        return if (r == 0) 0 else p.revents as i32;
    } else {
        var p = PollFd{ .fd = fd as i32, .events = events, .revents = 0 };
        while (true) {
            const r = poll(&p, 1, timeout_ms);
            if (r >= 0) return if (r == 0) 0 else p.revents as i32;
            if (__errno_location().* != 4) return -1; // EINTR：再等
        }
    }
}

const WinPollFd = struct { fd: u64, events: i16, revents: i16 }; // WSAPOLLFD（SOCKET 是 64 位）
const PollFd = struct { fd: i32, events: i16, revents: i16 }; // struct pollfd
extern fn WSAPoll(fds: *WinPollFd, n: u32, timeout: i32) i32;
extern fn poll(fds: *PollFd, n: u64, timeout: i32) i32;
extern fn __errno_location() *i32;

// ---------------------------------------------------------------- 任务（进程只有一个任务池）

var default_pool: ?*tasks.Pool = null;
var pool_once = sync.Once{};

// 进程的任务池：第一次用时建，cpu_count - 1 个线程（等的线程自己也干活）；建不起来时是没有线程的池子（就地按顺序跑）
export fn bs_tasks_default() *anyopaque {
    pool_once.call(|| {
        const n = thread.cpu_count();
        if (tasks.Pool.init(mem.gpa(), .{ .threads = if (n > 1) n - 1 else 0 })) |p| {
            default_pool = p;
        } else |_| {
            if (tasks.Pool.init(mem.gpa(), .{})) |p| default_pool = p else |_| {}
        }
    });
    return default_pool orelse #panic("hooks: can't create the task pool");
}

// 能同时干活的线程数（池子的线程 + 等着的调用方）
export fn bs_tasks_concurrency(pool: *anyopaque) u32 {
    return ((pool as *tasks.Pool).workers.len + 1) as u32;
}

// 一个单独的任务：一个只有它的组（等的时候帮着干别的）
const CTask = struct { g: tasks.Group };

// 把 f(ctx) 投进池子；给的句柄交给 bs_tasks_wait（每个句柄等一次）。分配不到时就地跑完、照样给句柄
export fn bs_tasks_spawn(pool: *anyopaque, f: *fn (?*anyopaque) void, ctx: ?*anyopaque) ?*anyopaque {
    if (mem.create(mem.gpa(), CTask)) |t| {
        t.* = .{ .g = .{ .pool = pool as *tasks.Pool } };
        if (t.g.spawn(call_c, .{ f, ctx })) |_| {} else |_| f(ctx);
        return t;
    } else |_| {
        f(ctx);
        return null;
    }
}

// 等它做完（这个线程先去干池子里别的活）、放掉句柄；句柄是 null 时什么都不做
export fn bs_tasks_wait(h: ?*anyopaque) void {
    const p = h orelse return;
    const t = p as *CTask;
    t.g.wait();
    mem.destroy(mem.gpa(), t);
}

// 把 [0, n) 切成至少 grain 个一块并行跑 f(ctx, start, end)；全部做完才返回
export fn bs_tasks_parallel_for(pool: *anyopaque, n: usize, grain: usize, f: *fn (?*anyopaque, usize, usize) void, ctx: ?*anyopaque) void {
    tasks.parallel_for(pool as *tasks.Pool, n, .{ .min_range = #max(grain, 1) }, |r| f(ctx, r.start, r.end));
}

// ---------------------------------------------------------------- 日志

// 一行日志写到标准错误："级别: [模块] 消息"；level 是 0 debug、1 info、2 warn、3 error，低于 log.level 的不写；module 可以是 null
export fn bs_log(level: u8, module: ?[*:0]const u8, msg: [*:0]const u8) void {
    if (level < (log.level as u8)) return;
    const names = [_][]const u8{ "debug: ", "info: ", "warn: ", "error: " };
    const w = io.stderr();
    w.write(names[#min(level, 3) as usize]) catch {};
    if (module) |m| {
        w.write("[") catch {};
        w.write(c.span(m)) catch {};
        w.write("] ") catch {};
    }
    w.write(c.span(msg)) catch {};
    w.write("\n") catch {};
}

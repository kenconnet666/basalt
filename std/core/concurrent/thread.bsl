//*
线程（std.md 第 2.1 节）：spawn 收“函数 + 参数元组”，参数按值拷给新线程。

    var t = try thread.spawn(a, .{ .name = "loader" }, load_all, .{ &queue, paths });
    defer t.deinit();
    // scope 结束时 join（等它做完）；要拿返回值写 const r = t.join();；不等它就 t.detach()
    thread.sleep(.from_ms(5));
    const n = thread.cpu_count();

做法：函数、参数、结果、状态放在分配的一块里，新线程经这一块的转接函数（按 C 的约定，交给 CreateThread / pthread_create）
*//
// #call 函数；名字在新线程里设（SetThreadDescription / pthread_setname_np），调试器、崩溃报告里看得到。
//*
状态用原子量交接：跑完的和 detach 的谁后到谁放那一块。
边界：起线程失败返回 error.system_resources；join / detach 只能一次（第二次 panic）；名字 Linux 只留前 15 个字节；
主线程返回时 detach 的线程直接被停掉（它们的 defer 不跑）。
还没做：优先级、亲和性、park / unpark、on_exit、线程结束时还拿着锁的检查（std.md 第 2.1 节的表）。
*//

import builtin;
import std.core.mem;
import std.core.diag.prof;
import std.core.math.time;
import std.core.posix;
import std.core.math.simd;

pub const Error = error{ system_resources, out_of_memory };

// 新线程默认的栈：8 MB（同 Linux 的默认；macOS 给新线程的只有 512 KB，编译器检查深的表达式时递归就溢出了，2026-12-14 的 CI）。
// 只是保留的地址范围，碰到的页才占内存（Windows 上按保留传，不整块提交）
pub const default_stack_size: usize = 8 << 20;

pub const Options = struct {
    name: []const u8 = "",
    stack_size: usize = 0, // 0：default_stack_size（不用系统的默认：macOS 的新线程只有 512 KB）
    flush_denormals: bool = false, // 新线程里非规格化的浮点当不当 0（MXCSR 按线程；新线程总是按这个设，不看创建它的线程）
};

const running: u8 = 0;
const finished: u8 = 1;
const detached: u8 = 2;

// 交给新线程的一块：函数、参数、结果、状态
const Block(F: type, A: type, R: type) = struct {
    f: F,
    args: A,
    result: R,
    state: u8,
    name: [64]u8,
    name_len: usize,
    a: mem.Allocator,
    ftz: bool,

    fn run(self: *Self) void {
        bs_thread_init();
        set_current_name(self.name[0..self.name_len]);
        simd.set_flush_denormals(self.ftz); // 两个平台一样：按选项设（Linux 的 pthread 会继承创建它的线程的，Windows 不继承）
        if (R == void) {
            #call(self.f, self.args);
        } else {
            self.result = #call(self.f, self.args);
        }
        mem.gpa_thread_exit(); // 这个线程的页交出去（全空的还给区，还有块在外面的等别的线程收养）
        bs_thread_exit();
        // 跑完：要是已经 detach 了，没人会来 join，自己放
        if (#atomic_cmpxchg(&self.state, running, finished, .acq_rel, .acquire)) |now| {
            if (now == detached) mem.destroy(self.a, self);
        }
    }

    fn win_entry(p: ?*anyopaque) u32 {
        const self = p.? as *Self;
        self.run();
        return 0;
    }

    fn posix_entry(p: ?*anyopaque) ?*anyopaque {
        const self = p.? as *Self;
        self.run();
        return null;
    }

    fn destroy(p: ?*anyopaque) void {
        const self = p.? as *Self;
        mem.destroy(self.a, self);
    }
};

// 一个线程；R 是线程函数的返回值
pub const Thread(R: type) = struct {
    handle: usize, // Windows 的 HANDLE、Linux 的 pthread_t
    block: ?*anyopaque, // 交接的那一块；join / detach 以后是 null
    result: *R,
    state: *u8,
    free: *fn (?*anyopaque) void,

    // 等它做完、拿它的返回值（join 和 detach 只能做一次）
    @releases
    pub fn join(self: *Self) R {
        if (self.block == null) #panic("thread: joined or detached twice");
        if (builtin.os == .windows) {
            _ = WaitForSingleObject(#ptr_from_int(*anyopaque, self.handle), 0xFFFFFFFF);
            _ = CloseHandle(#ptr_from_int(*anyopaque, self.handle));
        } else {
            _ = pthread_join(self.handle as u64, null);
        }
        if (R == void) {
            self.free(self.block);
            self.block = null;
        } else {
            const r = self.result.*;
            self.free(self.block);
            self.block = null;
            return r;
        }
    }

    // 不等它：它跑完自己放那一块
    @releases
    pub fn detach(self: *Self) void {
        if (self.block == null) #panic("thread: joined or detached twice");
        if (builtin.os == .windows) {
            _ = CloseHandle(#ptr_from_int(*anyopaque, self.handle));
        } else {
            _ = pthread_detach(self.handle as u64);
        }
        // 它还在跑：标成 detach，它跑完自己放；已经跑完了：这里放
        if (#atomic_cmpxchg(self.state, running, detached, .acq_rel, .acquire) != null) self.free(self.block);
        self.block = null;
    }

    // scope 结束时：还没 join / detach 就 join（返回值丢掉；要处理就显式 join）
    pub fn deinit(self: *Self) void {
        if (self.block == null) return;
        if (R == void) {
            self.join();
        } else {
            _ = self.join();
        }
    }
};

// 起一个线程跑 f(args…)；args 是元组，按值拷进去
pub fn spawn(a: mem.Allocator, opts: Options, f: $F, args: $A) Error!Thread(#return_type(F)) {
    const b = try mem.create(a, Block(F, A, #return_type(F)));
    b.f = f;
    b.args = args;
    b.state = running;
    b.a = a;
    b.ftz = opts.flush_denormals;
    b.name_len = #min(opts.name.len, b.name.len - 1);
    mem.copy(b.name[0..b.name_len], opts.name[0..b.name_len]);
    b.name[b.name_len] = 0;
    var handle: usize = 0;
    const stack = if (opts.stack_size > 0) opts.stack_size else default_stack_size;
    if (builtin.os == .windows) {
        const entry: *fn (?*anyopaque) u32 = Block(F, A, #return_type(F)).win_entry;
        const h = CreateThread(null, stack, entry, b, 0x10000, null); // STACK_SIZE_PARAM_IS_A_RESERVATION
        if (h == null) {
            mem.destroy(a, b);
            return error.system_resources;
        }
        handle = #int_from_ptr(h.?);
    } else {
        const entry: *fn (?*anyopaque) ?*anyopaque = Block(F, A, #return_type(F)).posix_entry;
        var attr: PthreadAttr = undefined;
        _ = pthread_attr_init(&attr);
        defer _ = pthread_attr_destroy(&attr);
        _ = pthread_attr_setstacksize(&attr, stack);
        var t: u64 = 0;
        if (pthread_create(&t, &attr, entry, b) != 0) {
            mem.destroy(a, b);
            return error.system_resources;
        }
        handle = t as usize;
    }
    return .{ .handle, .block = b, .result = &b.result, .state = &b.state, .free = Block(F, A, #return_type(F)).destroy };
}

// 当前线程睡一会儿
pub fn sleep(d: time.Duration) void {
    if (builtin.os == .windows) {
        Sleep(((d.ns + 999999) / 1000000) as u32);
    } else {
        var ts = Timespec{ .sec = (d.ns / 1000000000) as i64, .nsec = (d.ns % 1000000000) as i64 };
        while (nanosleep(&ts, &ts) != 0) {} // 被信号打断时接着睡剩下的
    }
}

// 让出 CPU（让别的就绪线程先跑）
pub fn yield_now() void {
    if (builtin.os == .windows) {
        _ = SwitchToThread();
    } else {
        _ = sched_yield();
    }
}

// 逻辑 CPU 的个数（Windows 是全部处理器组的）
pub fn cpu_count() usize {
    if (builtin.os == .windows) {
        return GetActiveProcessorCount(0xFFFF) as usize;
    } else {
        const n = sysconf(posix.sc_nprocessors_onln);
        return if (n > 0) n as usize else 1;
    }
}

// 当前线程的系统编号（调试、日志用）
pub fn current_id() u64 {
    if (builtin.os == .windows) {
        return GetCurrentThreadId() as u64;
    } else {
        return posix.thread_id(); // 系统调用号按架构、macOS 另外问（std/core/posix.bsl）
    }
}

// 给当前线程起名（调试器、Tracy、崩溃报告里显示）；Linux 只认前 15 个字节
pub fn set_current_name(name: []const u8) void {
    if (name.len == 0) return;
    prof.thread_name(name);
    if (builtin.os == .windows) {
        var wide: [64]u16 = undefined;
        const n = MultiByteToWideChar(65001, 0, name.ptr, name.len as i32, &wide, 63);
        if (n <= 0) return;
        wide[n as usize] = 0;
        _ = SetThreadDescription(GetCurrentThread(), &wide);
    } else {
        var buf: [16]u8 = undefined;
        const n = #min(name.len, 15);
        mem.copy(buf[0..n], name[0..n]);
        buf[n] = 0;
        if (posix.darwin) { // macOS 的只收名字、只改自己这个线程
            _ = darwin_setname(&buf);
        } else {
            _ = pthread_setname_np(pthread_self(), &buf);
        }
    }
}

// Windows
extern fn CreateThread(attr: ?*anyopaque, stack: usize, start: *fn (?*anyopaque) u32, param: ?*anyopaque, flags: u32, id: ?*u32) ?*anyopaque;
extern fn WaitForSingleObject(h: ?*anyopaque, ms: u32) u32;
extern fn CloseHandle(h: ?*anyopaque) i32;
extern fn Sleep(ms: u32) void;
extern fn SwitchToThread() i32;
extern fn GetActiveProcessorCount(group: u16) u32;
extern fn GetCurrentThreadId() u32;
// 运行时（basalt_rt.c）：线程开头 / 结束前（Linux 上装 / 放处理栈溢出用的备用栈）
extern fn bs_thread_init() void;
extern fn bs_thread_exit() void;
extern fn GetCurrentThread() ?*anyopaque;
extern fn SetThreadDescription(h: ?*anyopaque, name: [*]const u16) i32;
extern fn MultiByteToWideChar(cp: u32, flags: u32, src: [*]const u8, n: i32, dst: [*]u16, cap: i32) i32;

// Linux（glibc）
const PthreadAttr = struct { _opaque: [8]u64 }; // pthread_attr_t：56 字节、8 字节对齐
const Timespec = struct { sec: i64, nsec: i64 };
extern fn pthread_create(t: *u64, attr: ?*const PthreadAttr, start: *fn (?*anyopaque) ?*anyopaque, arg: ?*anyopaque) i32;
extern fn pthread_join(t: u64, ret: ?*?*anyopaque) i32;
extern fn pthread_detach(t: u64) i32;
extern fn pthread_self() u64;
extern fn pthread_setname_np(t: u64, name: [*:0]const u8) i32;
@link_name("pthread_setname_np") extern fn darwin_setname(name: [*:0]const u8) i32;
extern fn pthread_attr_init(attr: *PthreadAttr) i32;
extern fn pthread_attr_destroy(attr: *PthreadAttr) i32;
extern fn pthread_attr_setstacksize(attr: *PthreadAttr, size: usize) i32;
extern fn nanosleep(req: *const Timespec, rem: ?*Timespec) i32;
extern fn sched_yield() i32;
extern fn sysconf(name: i32) i64;

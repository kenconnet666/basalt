//*
线程（std.md 第 2.1 节）：spawn 收“函数 + 参数元组”，参数按值拷给新线程。

    var t = try thread.spawn(a, .{ .name = "loader" }, load_all, .{ &queue, paths });
    // 用完后调用 t.deinit()，提前返回也要释放。
    // scope 结束时 join（等它做完）；要拿返回值写 const r = t.join();；不等它就 t.detach()
    thread.sleep(.from_ms(5));
    const n = thread.cpu_count();

做法：函数、参数、结果、状态放在分配的一块里，新线程经这一块的转接函数（按 C 的约定，交给 CreateThread / pthread_create）；
按系统不同的原语（起线程、join、睡、CPU 数、起名）在 thread_os.windows.bsl / thread_os.posix.bsl（build.md 第 1 节的按目标挑实现）
*//
// #call 函数；名字在新线程里设（SetThreadDescription / pthread_setname_np），调试器、崩溃报告里看得到。
//*
状态用原子量交接：跑完的和 detach 的谁后到谁放那一块。
边界：起线程失败返回 error.system_resources；join / detach 只能一次（第二次 panic）；名字 Linux 只留前 15 个字节；
主线程返回时 detach 的线程直接被停掉（线程来不及自行收尾）。
还没做：优先级、亲和性、park / unpark、on_exit、线程结束时还拿着锁的检查（std.md 第 2.1 节的表）。
*//

import builtin;
import std.core.mem;
import std.heap;
import std.core.prof;
import std.core.time;
import std.sys;
import std.core.simd;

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
    trail: Trail, // 返回了错误：来路，join 那边接上

    fn run(self: *Self) void {
        bs_thread_init();
        set_current_name(self.name[0..self.name_len]);
        simd.set_flush_denormals(self.ftz); // 两个平台一样：按选项设（Linux 的 pthread 会继承创建它的线程的，Windows 不继承）
        if (R == void) {
            #call(self.f, self.args);
        } else {
            self.result = #call(self.f, self.args);
            self.trail = Trail.pack(&self.result);
        }
        heap.gpa_thread_exit(); // 这个线程的页交出去（全空的还给区，还有块在外面的等别的线程收养）
        bs_thread_exit();
        // 跑完：要是已经 detach 了，没人会来 join，自己放
        if (#atomic_cmpxchg(&self.state, running, finished, .acq_rel, .acquire)) |now| {
            if (now == detached) destroy(self);
        }
    }

    // 新线程的入口（按 C 的约定；thread_os.*.bsl 的 os_spawn 按系统挑一个交给系统）
    pub fn win_entry(p: ?*anyopaque) u32 {
        const self = p.! as *Self;
        self.run();
        return 0;
    }

    pub fn posix_entry(p: ?*anyopaque) ?*anyopaque {
        const self = p.! as *Self;
        self.run();
        return null;
    }

    fn destroy(p: ?*anyopaque) void {
        const self = p.! as *Self;
        self.trail.deinit();
        mem.destroy(self.a, self);
    }
};

// 一个线程，R 是线程函数的返回值（没有返回值的写 Thread(void)）
pub const Thread(R: type) = struct {
    handle: usize, // Windows 的 HANDLE、Linux 的 pthread_t
    block: ?*anyopaque, // 交接的那一块；join / detach 以后是 null
    result: *R,
    state: *u8,
    trail: *const Trail,
    free: *fn (?*anyopaque) void,

    // 等它做完、拿它的返回值（join 和 detach 只能做一次）
    @releases
    pub fn join(self: *Self) R {
        if (self.block == null) #panic("thread: joined or detached twice");
        os_join(self.handle);
        if (R == void) {
            self.free(self.block);
            self.block = null;
        } else {
            const r = self.result.*;
            self.trail.adopt();
            self.free(self.block);
            self.block = null;
            return r;
        }
    }

    // 不等它：它跑完自己放那一块
    @releases
    pub fn detach(self: *Self) void {
        if (self.block == null) #panic("thread: joined or detached twice");
        os_detach(self.handle);
        // 它还在跑：标成 detach，它跑完自己放；已经跑完了：这里放
        if (#atomic_cmpxchg(self.state, running, detached, .acq_rel, .acquire) != null) self.free(self.block);
        self.block = null;
    }

    // scope 结束时：还没 join / detach 就 join（返回值丢掉；要处理就显式 join）
    pub fn deinit(self: *Self) void {
        if (self.block == null) return;
        if (R == void) {
            self.join();
        } else if (comptime #type_kind(R) == .error_union) { // 它失败了也没人问：要知道就自己 join
            if (self.join()) |_| {} else |_| {}
        } else {
            _ = self.join();
        }
    }
};

// 起一个线程跑 f(args…)；args 是元组，按值拷进去
@runs_later
pub fn spawn(a: mem.Allocator, opts: Options, f: $F, @like(F) args: $A = .{}) !Thread(#return_type(F)) {
    const b = mem.create(a, Block(F, A, #return_type(F)));
    errdefer mem.destroy(a, b);
    b.f = f;
    b.args = args;
    b.state = running;
    b.a = a;
    b.ftz = opts.flush_denormals;
    b.trail = .{};
    b.name_len = #min(opts.name.len, b.name.len - 1);
    mem.copy(b.name[0..b.name_len], opts.name[0..b.name_len]);
    b.name[b.name_len] = 0;
    const stack = if (opts.stack_size > 0) opts.stack_size else default_stack_size;
    const handle = os_spawn(Block(F, A, #return_type(F)), b, stack);
    if (handle == null) {
        const why = if (comptime builtin.arch.starts_with("wasm")) error.unsupported else error.system_resources; // WebAssembly 只有一个线程
        return why;
    }
    return .{
        .handle,
        .block = b,
        .result = &b.result,
        .state = &b.state,
        .trail = &b.trail,
        .free = Block(F, A, #return_type(F)).destroy
    };
}

// 当前线程睡一会儿
pub fn sleep(d: time.Duration) void {
    os_sleep_ns(d.ns);
}

/// 睡到 t 那一刻；已经过了就不睡。隔一会儿做一次的循环用它，做事花的时间不会一圈圈攒着往后拖：
///     next = next + every; thread.sleep_until(next);
pub fn sleep_until(t: time.Instant) void {
    sleep(t.left());
}

// 让出 CPU（让别的就绪线程先跑）
pub fn yield_now() void {
    sys.yield_cpu();
}

// 逻辑 CPU 的个数（Windows 是全部处理器组的）
pub fn cpu_count() usize {
    return os_cpu_count();
}

// 当前线程的系统编号（调试、日志用）
pub fn current_id() u64 {
    return os_thread_id();
}

// 给当前线程起名（调试器、Tracy、崩溃报告里显示）；Linux 只认前 15 个字节
pub fn set_current_name(name: []const u8) void {
    if (name.len == 0) return;
    prof.thread_name(name);
    os_set_name(name);
}

// 运行时（std.sys.startup）：线程开头 / 结束前（Linux 上装 / 放处理栈溢出用的备用栈）
extern fn bs_thread_init() void;
extern fn bs_thread_exit() void;

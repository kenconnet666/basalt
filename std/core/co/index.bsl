//*
协程（std.md 第 3.2 节）：有栈的，普通函数跑在自己的栈上，套多深都能让出（事件版 Io 等 IO 时就是这样让的；按帧推进的脚本；
C 回调里挂起；生成器）。没有无栈的 async / await（用户 2026-12-17 定：只留有栈协程）。

    fn patrol(e: *Enemy) !void {
        while (true) {
            e.walk_to(0);  try co.wait_frames(60);       // 让出 60 次；被取消时返回 error.canceled
            e.walk_to(10); try co.wait_frames(60);
        }
    }
    var c = co.spawn(.{}, patrol, .{ &enemy }) catch |err| return err;
    c.resume();                                        // 每帧一次；跑到下一次让出或者做完
    c.deinit();                                        // 还挂着就取消，等它退出后再释放栈

    fn count(y: *co.Yielder(u32), n: u32) !void {      // 生成器：体里 try y.put(x) 交出一个值
        for i in [0..n) { try y.put(i as u32); }
    }
    for x in co.generator(u32, .{}, count, .{10}) { sum += x; }   // for 结束、提前 break 时放掉它

做法：栈按页向系统要（std.sys.pages：下面是保护页，溢出就崩；Windows 上按需提交，同系统的线程栈；同线程还回来的按大小缓存），
函数、参数、结果放在栈的最上面；切换在 context.bsl（按架构的汇编，只换栈和被调用方保存的寄存器，Windows 连 TEB 里的栈范围一起换），
别的都在这里。当前协程按线程记；协程里可以再 resume 别的协程。
边界：协程绑在创建它的线程上（debug 档换线程 resume 会 panic）；取消以后再让出也立刻返回 error.canceled（好逐层返回错误）；
取消以后还不做完（把 error.canceled 吞了又接着跑……又让出）的在 deinit 里 panic；栈默认 56 KB，按用途配。
*//

import builtin;
import std.core.mem;
import std.core.prof; // --profile 时切换报给 Tracy 的纤程

// ---------------------------------------------------------------- 有栈协程

// 一块栈（std.sys.pages 给、还；同 basalt_rt.h 的 BsStack）：能用的是 [lo, lo + size)；Windows 上 [limit, lo + size) 已经提交、
// base 是保留的起点、guarantee 是栈溢出时留给处理的字节（别的系统 limit = lo、guarantee = 0）
pub const Stack = struct { lo: [*]u8, size: usize, limit: [*]u8, base: [*]u8, guarantee: usize };

extern fn bs_stack_alloc(out: *Stack, size: usize, top: usize) bool;
extern fn bs_stack_free(s: *const Stack) void;

// 第一次切进去的帧最多多大（各架构的 context_make；PowerPC 64 带向量寄存器的最大）：和交接的一块一起先提交
const first_frame = 1024;

// 让出的函数都返回它：协程被取消时是 error.canceled，逐层返回错误

/// 事件循环里的协程（io.Evented、io.SimIo）的栈：里面跑的是平常的代码，局部的缓冲区几十上百 KB 是常事，同 Windows 的线程、
/// 主协程一样大。用到的页才真占内存，连接多也不多花；32 位的地址不够分，小一点
pub const roomy_stack: usize = if (#size_of(usize) == 8) 1024 * 1024 else 256 * 1024;

pub const Options = struct {
    stack_size: usize = 56 * 1024, // 能用的栈（取整到页；另外有一页保护页）
};

const State = enum(u8) { created, running, suspended, done, never_started };

/// 活着的协程的花名册：从外面看每个停在哪用（basalt stacks，std/diag/debugger/fibers.bsl）。别的进程按这个样子读：
/// 字段只在后面加；Fiber 里各样在第几个字节写在这里，工具不用和程序是同一版
pub const Roster = struct {
    magic: u64 = 0x6261_7361_6c74_636f, // "basaltco"
    first: ?*Fiber = null,
    next_at: u32 = 0,
    sp_at: u32 = 0,
    state_at: u32 = 0,
    stack_at: u32 = 0,
    created: u8 = State.created as u8,
    suspended: u8 = State.suspended as u8,
    lock: u8 = 0
};
var roster: Roster = .{
    .next_at = #offset_of(Fiber, "next") as u32, .sp_at = #offset_of(Fiber, "sp") as u32,
    .state_at = #offset_of(Fiber, "state") as u32, .stack_at = #offset_of(Fiber, "stack") as u32
};

fn enlist(f: *Fiber) void {
    while (#atomic_rmw(&roster.lock, .xchg, 1, .acquire) != 0) #spin_hint();
    f.next = roster.first;
    if (roster.first) |x| x.prev = f;
    roster.first = f;
    #atomic_store(&roster.lock, 0, .release);
}

fn delist(f: *Fiber) void {
    while (#atomic_rmw(&roster.lock, .xchg, 1, .acquire) != 0) #spin_hint();
    if (f.prev) |x| x.next = f.next else roster.first = f.next;
    if (f.next) |x| x.prev = f.prev;
    #atomic_store(&roster.lock, 0, .release);
}

/// 看停着的协程要哪几段内存：花名册自己、每个协程的头、它栈顶的 top 个字节。each 收（地址、多大），给假就停。at 是花名册在哪，
/// 0 是这个程序自己的（别的进程的先按符号找到它）。崩溃转储用（std.diag.minidump）：那时别的线程可能正停在登记到一半的地方，
/// 所以不拿锁、不分配，内存都经 read 读，读不到的跳过；字段在第几个字节照花名册写的，不靠自己的 Fiber
pub fn parked_memory(at: usize, top: usize, read: Fn(usize, []u8) bool, each: Fn(usize, usize) bool) void {
    const from = if (at != 0) at else #int_from_ptr(&roster);
    var r: Roster = undefined;
    if (!read(from, (&r as [*]u8)[0..#size_of(Roster)]) or r.magic != Roster{}.magic) return;
    if (!each(from, #size_of(Roster))) return;
    const word: Fn(usize) usize = |x| => {
        var v: usize = 0;
        return if (read(x, (&v as [*]u8)[0..#size_of(usize)])) v else 0;
    };
    const head = #max(r.next_at, r.sp_at, r.state_at, r.stack_at + #size_of(usize) as u32) as usize + #size_of(usize);
    var f = if (r.first) |x| #int_from_ptr(x) else 0;
    var seen: usize = 0;
    while (f != 0 and seen < 100_000) : (seen += 1) {
        if (!each(f, head)) return;
        var state: [1]u8 = undefined;
        const sp = word(f + r.sp_at as usize);
        const lo = word(f + r.stack_at as usize); // Stack 的头两样：从哪起、多大
        const size = word(f + r.stack_at as usize + #size_of(usize));
        if (read(f + r.state_at as usize, &state)
                and state[0] in .{ r.created, r.suspended }
                and sp >= lo
                and sp < lo + size)
            if (!each(sp, #min(top, lo + size - sp))) return;
        f = word(f + r.next_at as usize);
    }
}

// 不分返回类型的有栈协程（在交接的那一块的最前面）：Coroutine(R) 包着它；调度器（事件版 Io）直接管一群它
pub const Fiber = struct {
    sp: ?*anyopaque, // 它挂起时的栈顶
    back: ?*anyopaque, // resume 它的那边的栈顶
    outer: ?*Fiber, // resume 它之前的当前协程（协程里再 resume 别的）
    prof_name: ?[*:0]const u8 = null, // --profile 时报给 Tracy 的纤程名字（第一次切进去时取）
    stack: Stack, // bs_stack_alloc 给的
    state: State,
    canceled: bool,
    sched: ?*anyopaque, // 调度器私用（事件版 Io：停下来等的时候指向“在等什么”的记录，取消时照它撤）
    yielder: ?*anyopaque = null, // 生成器：体里的 Yielder（交出的值放在那），体开始跑时填
    next: ?*Fiber = null, // 花名册（roster）里前后的
    prev: ?*Fiber = null,
    owner: usize, // 创建它的线程（那个线程的 thread_mark 的地址）：协程绑在这个线程上
    // --sanitize=address：它自己的假栈（ASan 的 detect_stack_use_after_return）、resume 它的那边的栈（切回去时告诉 ASan）
    asan_fake: ?*anyopaque = null,
    back_lo: ?[*]const u8 = null,
    back_size: usize = 0,

    // 跑到它下一次让出或者做完（做完了、正在跑的再 resume 会 panic；debug 档在别的线程上 resume 也 panic）
    pub fn resume(self: *Fiber) void {
        if (self.is_done()) #panic("co: resumed a finished coroutine");
        if (self.state == .running) #panic("co: resumed a running coroutine (from inside itself?)");
        if (builtin.mode == .debug and self.owner != #int_from_ptr(&thread_mark))
            #panic("co: resumed a coroutine on another thread (a coroutine stays on the thread that made it: its thread-locals and the current coroutine are per thread)");
        switch_in(self);
    }

    pub fn is_done(self: *const Fiber) bool {
        return self.state == .done or self.state == .never_started;
    }

    // 取消：叫醒它，它正在等的让出返回 error.canceled（没开始的就不跑了）
    pub fn cancel(self: *Fiber) void {
        if (self.is_done()) return;
        self.canceled = true;
        if (self.state == .created) {
            self.state = .never_started;
            return;
        }
        if (self.state == .suspended) switch_in(self);
    }

    // 放掉栈（连着放在上面的交接的一块）：还挂着就先取消（让出点返回 error.canceled）；取消了还不做完是错（panic）
    pub fn destroy(self: *Fiber) void {
        if (self.state == .running) #panic("co: destroyed a running coroutine");
        self.cancel();
        if (!self.is_done()) #panic("co: a coroutine was canceled but kept going (an error.canceled was swallowed?)");
        delist(self);
        if (context_limit(self.sp)) |limit| self.stack.limit = limit; // Windows：用到哪提交到哪（缓存再拿出来时照它）
        bs_stack_free(&self.stack);
    }
};

threadlocal var current_fiber: ?*Fiber = null;

// 认线程用：每个线程一份，地址各不相同（比问系统的线程编号省一次系统调用）
threadlocal var thread_mark: u8 = 0;

// 测试里协程 panic 以后运行时跳回测试框架时调（运行时里是弱符号）：那个协程不会再跑了，当前协程清掉
export fn bs_co_after_panic() void {
    current_fiber = null;
}

// 切栈时告诉 AddressSanitizer（compiler-rt 的 common_interface_defs.h 的协议）：切走前 start（要去的栈的范围、存下自己的假栈），
// 切回来后 finish（取回假栈、拿到从哪个栈切过来的）。不开 ASan 时条件编译期就知道，什么都不生成
fn switch_in(f: *Fiber) void {
    const outer = current_fiber;
    f.outer = outer;
    current_fiber = f;
    f.state = .running;
    if (builtin.profile) { // Tracy 的纤程：协程里的区段跨过让出也各算各的；回来时回到 resume 它的那个（协程里 resume 的）或者线程自己
        if (f.prof_name == null) f.prof_name = prof.fiber_name();
        prof.fiber_enter(f.prof_name.!);
    }
    defer {
        if (builtin.profile) {
            if (outer != null) prof.fiber_enter(outer.prof_name.!) else prof.fiber_leave();
        }
    }
    if (builtin.sanitize == .address) {
        var fake: ?*anyopaque = null;
        __sanitizer_start_switch_fiber(&fake, f.stack.lo, f.stack.size);
        context_switch(&f.back, f.sp.!);
        __sanitizer_finish_switch_fiber(fake, null, null);
    } else {
        context_switch(&f.back, f.sp.!);
    }
}

fn switch_out(f: *Fiber, to: State) void {
    f.state = to;
    current_fiber = f.outer;
    if (builtin.sanitize == .address) {
        // 做完了不再回来：不存假栈（ASan 放掉它）
        const save: ?*?*anyopaque = if (to == .done) null else &f.asan_fake;
        __sanitizer_start_switch_fiber(save, f.back_lo, f.back_size);
        context_switch(&f.sp, f.back.!);
        __sanitizer_finish_switch_fiber(f.asan_fake, &f.back_lo, &f.back_size); // 又被 resume：记下这回是从哪个栈切过来的
    } else {
        context_switch(&f.sp, f.back.!);
    }
}

extern fn __sanitizer_start_switch_fiber(fake_stack_save: ?*?*anyopaque, bottom: ?[*]const u8, size: usize) void;
extern fn __sanitizer_finish_switch_fiber(
    fake_stack_save: ?*anyopaque, bottom_old: ?*?[*]const u8, size_old: ?*usize
) void;

// 让出：回到 resume 它的地方，下次 resume 从这里接着跑。被取消了返回 error.canceled（取消以后再让出也是）
pub fn yield_now() !void {
    const f = current_fiber ?? #panic("co.yield_now: not inside a coroutine");
    if (f.canceled) return error.canceled;
    switch_out(f, .suspended);
    if (f.canceled) return error.canceled;
}

// 让出 n 次（按帧推进的脚本：每帧 resume 一次）
pub fn wait_frames(n: u32) !void {
    for _ in [0..n) { (try yield_now()); }
}

// 现在在不在有栈协程里
pub fn in_coroutine() bool {
    return current_fiber != null;
}

// 现在跑着的有栈协程（不在协程里是空）
pub fn current() ?*Fiber {
    return current_fiber;
}

// 给调度器用的让出：不看取消（等的 IO 还在飞时不能提前回来，不然内核往已经用作别的的栈上写）
pub fn park() void {
    const f = current_fiber ?? #panic("co.park: not inside a coroutine");
    switch_out(f, .suspended);
}

// 交接的一块（放在栈的最上面）：Fiber 在最前面、结果、函数和参数
const Block(F: type, A: type, R: type) = struct {
    fiber: Fiber,
    result: R,
    f: F,
    args: A,

    // 协程的入口（运行时的跳板调的，不返回）：跑完就切回去、不再回来
    fn entry(p: ?*anyopaque) void {
        const self = p.! as *Self;
        if (builtin.sanitize == .address)
            __sanitizer_finish_switch_fiber(null, &self.fiber.back_lo, &self.fiber.back_size); // 第一次切进来
        if (R == void) {
            #call(self.f, self.args);
        } else {
            self.result = #call(self.f, self.args);
        }
        switch_out(&self.fiber, .done);
        #panic("co: a finished coroutine was resumed");
    }
};

// 有栈协程；R 是函数的返回值（让出的函数一般是 !void）
pub const Coroutine(R: type) = struct {
    fiber: ?*Fiber, // deinit 以后是 null
    out: *R,

    // 跑到它下一次让出或者做完（做完了、正在跑的再 resume 会 panic）
    pub fn resume(self: *Self) void {
        const f = self.fiber ?? #panic("co.Coroutine.resume: already released");
        f.resume();
    }

    pub fn is_done(self: *const Self) bool {
        const f = self.fiber ?? return true;
        return f.is_done();
    }

    // 只有入口实际运行完才写入结果。未启动就取消、已交出或已释放时都不能读取旧栈。
    pub fn result(self: *const Self) R {
        const f = self.fiber ?? #panic("co.Coroutine.result: already released");
        if (f.state == .never_started) #panic("co.Coroutine.result: canceled before start");
        if (f.state != .done) #panic("co.Coroutine.result: it hasn't finished");
        return self.out.*;
    }

    // 取消：叫醒它，它正在等的让出返回 error.canceled（没开始的就不跑了）
    pub fn cancel(self: *Self) void {
        if (self.fiber) |f| f.cancel();
    }

    // 放掉栈：还挂着就先取消（让出点返回 error.canceled）；取消了还不做完是错（panic）
    pub fn deinit(self: *Self) void {
        const f = self.fiber ?? return;
        self.fiber = null;
        f.destroy();
    }

    // 交出栈：之后由拿到的一方 destroy（调度器用），这个句柄不再管它
    @releases
    pub fn into_fiber(self: *Self) *Fiber {
        const f = self.fiber ?? #panic("co.Coroutine.into_fiber: already released");
        self.fiber = null;
        return f;
    }
};

// 起一个有栈协程跑 f(args…)（args 是元组，按值拷进去）；先不跑，第一次 resume() 才开始
@runs_later
pub fn spawn(opts: Options, f: $F, @like(F) args: $A = .{}) !Coroutine(#return_type(F)) {
    const block_size = #size_of(Block(F, A, #return_type(F)));
    const overhead = #checked_add(block_size, 64) ?? return error.out_of_memory;
    const size = #checked_add(opts.stack_size, overhead) ?? return error.out_of_memory;
    if (comptime builtin.arch.starts_with("wasm"))
        #panic("std.core.co: WebAssembly can't switch stacks, so there are no coroutines there (io.run works everywhere, one thing at a time)");
    var stack: Stack = undefined;
    if (!bs_stack_alloc(&stack, size, overhead + first_frame)) return error.out_of_memory;
    // 交接的一块放在最上面（按 64 对齐），下面是栈
    const at = (#int_from_ptr(stack.lo) + stack.size - block_size) & ~(63 as usize);
    const b = #ptr_from_int(*Block(F, A, #return_type(F)), at);
    b.fiber = .{
        .sp = null,
        .back = null,
        .outer = null,
        .stack,
        .state = .created,
        .canceled = false,
        .sched = null,
        .owner = #int_from_ptr(&thread_mark)
    };
    b.f = f;
    b.args = args;
    b.fiber.sp = context_make(&b.fiber.stack, #ptr_from_int([*]u8, at), Block(F, A, #return_type(F)).entry, b);
    enlist(&b.fiber);
    return .{ .fiber = &b.fiber, .out = &b.result };
}

fn call_raw(start: *fn (?*anyopaque) void, ctx: ?*anyopaque) void {
    start(ctx);
}

// 起一个不分类型的有栈协程跑 start(ctx)（调度器用；做完以后 destroy 它）
pub fn spawn_raw(opts: Options, start: *fn (?*anyopaque) void, ctx: ?*anyopaque) !*Fiber {
    var c = try spawn(opts, call_raw, .{ start, ctx });
    return c.into_fiber();
}

// ---------------------------------------------------------------- 生成器

//*
生成器：体 f(y, args…) 跑在自己的栈上（同 spawn），try y.put(x) 交出一个值、停下；next() 跑到下一个 put、给出那个值，体做完是 null。

    var g = co.generator(u32, .{}, count, .{3});
    defer g.deinit();
    while (g.next()) |x| { … }

args 是元组，按值拷进去；先不跑，第一次 next() 才开始。提前放掉还挂着的（deinit、for 里 break）：它停着的 put
返回 error.canceled，体经 defer / errdefer 收尾退出（吞了 error.canceled 接着跑是错，同有栈协程）。体返回别的错误时 next() 给 null，
err() 拿到它。栈要不到时停下（同 mem.alloc，std.md 第 0.1 节）。绑在创建它的线程上；一个生成器只有一个主人（不要复制以后两边都用）。
*//
pub const Yielder(T: type) = struct {
    value: T = undefined,

    // 交出 x、停下，下次 next() 从这里接着跑；生成器被放掉时返回 error.canceled（体要把它交出去）
    pub fn put(self: *Self, x: T) !void {
        self.value = x;
        try yield_now();
    }
};

pub const Generator(T: type) = struct {
    c: Coroutine(?anyerror),

    pub const Item = T;

    // 跑到下一个 put、给出那个值；体做完了是 null（之后再 next 还是 null）
    pub fn next(self: *Self) ?T {
        if (self.c.is_done()) return null;
        self.c.resume();
        if (self.c.is_done()) return null;
        const f = self.c.fiber.!;
        return (f.yielder.! as *Yielder(T)).value;
    }

    // 体返回的错误：做完以后才有；没做完、正常做完、被放掉的是 null
    pub fn err(self: *const Self) ?anyerror {
        const f = self.c.fiber ?? return null;
        if (f.state != .done) return null;
        return self.c.result();
    }

    // 放掉栈：还挂着就先取消（它停着的 put 返回 error.canceled）
    pub fn deinit(self: *Self) void {
        self.c.deinit();
    }
};

// 体的实参：y 在最前面，后面是 args 的各项（#call 按字段的先后当实参，名字不要紧）
fn WithYielder(T: type, A: type) type {
    comptime var fs: [#fields(A).len + 1]#StructField = undefined;
    fs[0] = .{ .name = "y", .type = *Yielder(T) };
    for f, i in #fields(A), [0..) { fs[i + 1] = .{ .name = f.name, .type = f.type }; }
    return #Struct(&fs);
}

// 生成器的入口：体的 Yielder 放在它自己的栈上，地址记进协程（next 从那取值）
const GenBody(T: type, F: type, A: type) = struct {
    fn run(f: F, args: A) ?anyerror {
        var y = Yielder(T){};
        current_fiber.!.yielder = &y;
        var all: WithYielder(T, A) = undefined;
        all.y = &y;
        for x in #fields(A) { #field(all, x.name) = #field(args, x.name); }
        if (#type_kind(#return_type(F)) == .error_union) {
            #call(f, all) catch |e| return e;
        } else {
            #call(f, all);
        }
        return null;
    }
};

// 起一个生成器跑 f(y, args…)：f 是 fn (y: *Yielder(T), …) !void
pub fn generator(T: type, opts: Options, f: $F, args: $A = .{}) Generator(T) {
    const c = spawn(opts, GenBody(T, F, A).run, .{ f, args }) catch mem.out_of_memory();
    return .{ .c };
}

// 崩溃处理（std.md 第 0.1 节）：访问违例、栈溢出、非法指令、总线错误、算术异常……打出是什么、正在跑的测试（有的话）、
// 调用栈，退出码 102（panic 是 101）。调试器挂着时不管（Windows 的未处理异常过滤器本来就轮不到；POSIX 上调试器先截信号）。
// panic 打调用栈（bs_panic_stack）也在这里：同一套按平台走栈。
//
// Windows：未处理异常过滤器在另一个线程里报（栈溢出时出事的线程没有栈可用了），按出事时的 CONTEXT 用系统的
// RtlLookupFunctionEntry / RtlVirtualUnwind 走栈（x64 和 ARM64 都按 .pdata；没有展开信息的是叶函数）。
// POSIX：信号处理在备用栈上跑（std.sys.startup 给每个线程装的），先经展开器跨过信号帧往上走；没跨过去（静态链接的 musl：
// sigreturn 的跳板没有展开信息）就按出事时的帧指针走。信号上下文、sigaction 的布局按系统、架构、C 库各不相同，
// 下面的表照各自的头文件（Linux 的 uapi、glibc / musl / bionic、Darwin；对照 Zig 的 std/debug/cpu_context.zig、std/c.zig）。
import builtin;
import .output.{Buffer};
import .streams;
import .frames;
import .last_words;
import .turn;

extern fn bs_crash_header(what: [*:0]const u8, running: ?[*:0]const u8) void;
extern fn bs_current_test() ?[*:0]const u8;
extern fn bs_thread_init() void;
extern fn _exit(code: i32) noreturn;

// std.sys.startup 在进程开头调：装崩溃处理。开了消毒器时让给它的处理（报告更全），只把标准输出改成不缓冲：
// 消毒器报了错直接中止进程，不刷 stdio 的缓冲，中止前写的都要在
export fn bs_crash_install() void {
    keep_on_broken_pipe();
    if (builtin.sanitize != .none) {
        streams.unbuffer_stdout();
        return;
    }
    bs_thread_init(); // 主线程的处理栈（Windows 是栈溢出时留的余量，POSIX 是备用栈）；别的线程起来时 std 调它
    if (builtin.os == .windows) {
        _ = SetUnhandledExceptionFilter(on_exception);
        _ = AddVectoredExceptionHandler(1, on_first_chance);
    } else {
        var act = Action{};
        act.set(on_signal, action_flags);
        for sig in signals { _ = sigaction(sig, &act, null); }
    }
}

// ASan 在 macOS 上默认报完 abort（退出码 134）；同别的平台（默认就是这样）退出码是 1（用例照它查）。不开 ASan 时没人读它
export fn __asan_default_options() [*:0]const u8 {
    return "abort_on_error=0";
}

const overflowed = "stack overflow (recursion that never ends, or a deep one: a thread can have more, 'thread.spawn(a, .{ .stack_size = … }, …)', and so can what runs in an event loop, 'io.Evented.init(a, .{ .stack_size = … })')";

// 打调用栈的时候（符号化本身出了 panic、崩溃）又进来：不再打（符号化的锁已经在手上，再拿会死锁）
threadlocal var in_stack_trace = false;

pub const panic_stack = bs_panic_stack;

// panic（std.diag.runtime 的 bs_panic）打调用栈：从这里开始走，运行时自己的帧按名字去掉（frames.FrameInfo.runtime）
@inline(.never)
export fn bs_panic_stack() void {
    if (in_stack_trace) return;
    in_stack_trace = true;
    var pcs: [64]usize = undefined;
    var n: u32 = 0;
    if (builtin.os == .windows) {
        var into = Few{ .pcs = &pcs };
        // 同崩溃处理按上下文走：Windows ARM64 上 RtlCaptureStackBackTrace 跨过了生成的函数的帧（2026-12-13 CI 的 run/index_oob）
        var ctx: Context = .{};
        RtlCaptureContext(&ctx);
        walk_context(&ctx, &into);
        n = into.n;
    } else {
        n = frames.capture_stack(&pcs, 64, 1);
    }
    frames.print_frames(&pcs, n, true);
    in_stack_trace = false;
}

fn print_crash_frames(deep: *frames.Deep) void {
    if (in_stack_trace) return;
    in_stack_trace = true;
    deep.print();
    in_stack_trace = false;
}

// panic 只要里面的几十层
const Few = struct {
    pcs: []usize,
    n: u32 = 0,

    fn add(self: *Few, pc: usize) bool {
        self.pcs[self.n] = pc;
        self.n += 1;
        return self.n < self.pcs.len;
    }
};

// debug 档填的记号（放掉的内存 0xdd、没给过值的 0xaa）当指针用了：高的 4 个字节看得出来，低的常加了偏移
fn is_mark(x: u64) bool {
    const top = x >> 32;
    return top == 0xdddd_dddd or top == 0xaaaa_aaaa;
}

// ---------------------------------------------------------------- Windows

// CONTEXT：整块按字节存（x64 1232 字节、ARM64 912 字节，16 对齐），只读写下面几个寄存器
const arm64 = builtin.arch == "aarch64";
const context_size: usize = if (arm64) 0x390 else 0x4d0;
const Context = struct {
    @align(16) bytes: [context_size]u8 = #zero([context_size]u8),

    fn reg(self: *Context, offset: usize) *u64 {
        return &self.bytes[offset] as *u64;
    }
    fn pc(self: *Context) *u64 {
        return self.reg(if (arm64) 0x108 else 0xf8); // Pc / Rip
    }
    fn sp(self: *Context) *u64 {
        return self.reg(if (arm64) 0x100 else 0x98); // Sp / Rsp
    }
    fn lr(self: *Context) *u64 {
        return self.reg(0xf8); // ARM64 的 Lr
    }
};

const ExceptionRecord = struct {
    code: u32,
    flags: u32,
    record: ?*anyopaque,
    address: ?*anyopaque,
    count: u32,
    info: [15]usize,
};
const ExceptionPointers = struct { record: *ExceptionRecord, context: *Context };

// 在报告线程上：出事的线程的异常和它正在跑的测试（测试名是按线程的）
const Crash = struct { info: *ExceptionPointers, running: ?[*:0]const u8 };

// 堆损坏（写过了头、放了两次）：Windows 自己发现时不经未处理异常的那条路，默认一声不吭就把进程结束了——退出码是 0xC0000374，
// 什么都没打。向量化的处理排在最前面，截得到（同 Chromium 的 Crashpad）；别的异常不管，照旧往下走
// 跳到了不是代码的地方也在这里报（坏的函数指针；发布档里坏的枚举值走进 switch 的跳转表）：系统沿着栈找谁接时，这一层认不出来就走歪了，
// 到不了“没人接”那一步，进程一声不吭地没了（2026-12-28 写小解释器时碰到的）。这样的谁也接不住，不用等
fn on_first_chance(info: *ExceptionPointers) i32 {
    if (walking) _ = TerminateProcess(GetCurrentProcess(), 102); // 走栈时读到了栈的外面：说了是什么、栈就打到这里
    if (info.record.code == access_violation and info.record.info[0] == 8) return on_exception(info);
    if (info.record.code != heap_corruption) return 0; // EXCEPTION_CONTINUE_SEARCH
    turn.take();
    streams.dump_capture();
    // 在这个线程上报，不另起线程：它多半正拿着堆的锁，新线程一要内存就卡住；栈是够的（不是栈溢出）
    var crash = Crash{ .info, .running = bs_current_test() };
    _ = report(&crash);
    last_words.speak();
    _ = TerminateProcess(GetCurrentProcess(), 102);
    return 1;
}

const access_violation: u32 = 0xc0000005;
const heap_corruption: u32 = 0xc0000374;

fn on_exception(info: *ExceptionPointers) i32 {
    turn.take();
    streams.dump_capture(); // 这个测试到出事为止的输出
    var crash = Crash{ .info, .running = bs_current_test() };
    const thread = CreateThread(null, 1 << 20, report, &crash, 0, null);
    if (thread != null) _ = WaitForSingleObject(thread, 10000);
    last_words.speak();
    _ = TerminateProcess(GetCurrentProcess(), 102);
    return 1; // EXCEPTION_EXECUTE_HANDLER（到不了）
}

threadlocal var walking = false; // 正在走一个对不上的栈（first_return）

fn report(crash: *Crash) u32 {
    const rec = crash.info.record;
    var what: Buffer = .{};
    switch (rec.code) {
        0xc00000fd => what.text(overflowed),
        access_violation => {
            what.text("access violation ");
            what.text(switch (rec.info[0]) {
                1 => "writing",
                8 => "executing",
                else => "reading",
            });
            what.text(" address ");
            what.hex(rec.info[1]);
            what.mark(rec.info[1], #size_of(usize));
            if (rec.info[0] == 8)
                what.text(" (a bad function pointer, or a switch over a value its enum doesn't have)");
            // 不成样子的地址 CPU 不给出来（报 0xffffffffffffffff）：看寄存器里有没有记号
            if (rec.info[1] == ~(0 as usize)) for i in [0 as usize .. 16) {
                const held = crash.info.context.reg((if (arm64) 8 else 0x78) + i * 8).*;
                if (!is_mark(held)) continue;
                what.mark(held, 8);
                break;
            }
        },
        0xc000001d => what.text("illegal instruction"),
        heap_corruption => what.text(
            "heap corruption (something wrote past its memory or freed it twice, maybe long before this)"
        ),
        else => {
            what.text("exception ");
            what.hex(rec.code);
        },
    }
    bs_crash_header(what.end_z(), crash.running);
    var ctx = crash.info.context.*; // 走栈会改它
    var deep: frames.Deep = .{};
    walk_context(&ctx, &deep);
    // 异常位置指向出错的指令，符号化按返回地址减一
    if (deep.total != 0) deep.pcs[0] += 1;
    print_crash_frames(&deep);
    return 0;
}

// 按寄存器走栈：第一个是 ctx 的 PC，往后是一层层的返回地址，一层层交给 to（Deep、Few）
fn walk_context(ctx: *Context, to: *$S) void {
    var n: usize = 0;
    while (true) {
        const pc = ctx.pc().*;
        if (pc == 0) break;
        const more = to.add(pc as usize + (if (n == 0) 1 else 0) as usize); // 第一个是出错的指令，按返回地址的写法存（符号化统一减一）
        if (!more) break;
        n += 1;
        const sp = ctx.sp().*;
        var base: u64 = 0;
        if (RtlLookupFunctionEntry(pc, &base, null)) |entry| {
            var data: ?*anyopaque = null;
            var frame: u64 = 0;
            _ = RtlVirtualUnwind(0, base, pc, entry, ctx, &data, &frame, null);
        } else if (arm64) {
            ctx.pc().* = ctx.lr().*; // 叶函数：返回地址在 LR
            ctx.lr().* = 0;
        } else if (n == 1) { // 跳到了不是代码的地方：调过去的返回地址就在栈顶，switch 的跳转表跳过去的要往上找
            walking = true;
            const found = first_return(ctx);
            walking = false;
            const at = found ?? break;
            ctx.pc().* = #ptr_from_int(*const u64, at as usize).*;
            ctx.sp().* = at + 8;
        } else {
            ctx.pc().* = #ptr_from_int(*const u64, sp as usize).*; // 叶函数：返回地址在栈顶
            ctx.sp().* = sp + 8;
        }
        if (ctx.sp().* < sp) break; // 栈只往高处退；对不上就停
    }
}

// 栈上从 ctx 的 sp 起第一个真的返回地址放在哪：从它往外一层层退得到线程的开头才算——这一层自己的地方里留着以前调用剩下的旧地址，
// 光看像不像会认错。读到栈的外面不出事：经系统读
fn first_return(ctx: *const Context) ?u64 {
    var from = ctx.*;
    const sp = from.sp().*;
    var words: [4096]u64 = undefined; // 报告在另起的线程上跑，栈有 1 MB
    var size: usize = 0;
    while (size < #size_of([4096]u64)) { // 一页页读，读到栈底为止
        const step = #min(4096 - (sp + size) % 4096, #size_of([4096]u64) - size) as usize;
        var got: usize = 0;
        if (ReadProcessMemory(GetCurrentProcess(), sp + size, words[size / 8 ..].ptr, step, &got) == 0) break;
        size += step;
    }
    for x, i in words[0 .. size / 8], [0..) {
        const at = sp + i * 8;
        var base: u64 = 0;
        const entry = RtlLookupFunctionEntry(x, &base, null) ?? continue;
        if (base + (entry as *const u32).* == x) continue; // 正好是函数的开头：是个函数指针，不是返回地址
        var trial = ctx.*;
        trial.pc().* = x;
        trial.sp().* = at + 8;
        if (leads_home(&trial)) return at;
    }
    return null;
}

// 最外面一层是线程的开头（RtlUserThreadStart），或者协程的开头（在程序自己里）
fn leads_home(ctx: *Context) bool {
    var last: ?*anyopaque = null;
    var last_base: u64 = 0;
    for depth in [0..64) {
        const pc = ctx.pc().*;
        if (pc == 0) {
            const own: *fn (*Crash) u32 = report;
            var base: u64 = 0;
            // 直接写它的名字拿到的是自己程序里跳过去的那一小段，要问系统
            const outermost = GetProcAddress(GetModuleHandleA("ntdll.dll") ?? return false, "RtlUserThreadStart")
                ?? return false;
            if (last == RtlLookupFunctionEntry(#int_from_ptr(outermost), &base, null)) return last != null;
            _ = RtlLookupFunctionEntry(#int_from_ptr(own), &base, null);
            return last_base == base and depth > 1;
        }
        const sp = ctx.sp().*;
        var base: u64 = 0;
        const entry = RtlLookupFunctionEntry(pc, &base, null) ?? return false;
        last = entry;
        last_base = base;
        var data: ?*anyopaque = null;
        var frame: u64 = 0;
        _ = RtlVirtualUnwind(0, base, pc, entry, ctx, &data, &frame, null);
        if (ctx.sp().* <= sp) return false;
    }
    return true; // 很深：对得上六十多层，不会是碰巧
}

extern fn SetUnhandledExceptionFilter(filter: *fn (*ExceptionPointers) i32) ?*anyopaque;
extern fn AddVectoredExceptionHandler(first: u32, handler: *fn (*ExceptionPointers) i32) ?*anyopaque;
extern fn CreateThread(
    attrs: ?*anyopaque, stack: usize, start: *fn (*Crash) u32, arg: *Crash, flags: u32, id: ?*u32
) ?*anyopaque;
extern fn WaitForSingleObject(handle: *anyopaque, ms: u32) u32;
extern fn TerminateProcess(process: *anyopaque, code: u32) i32;
extern fn GetCurrentProcess() *anyopaque;
extern fn ReadProcessMemory(process: *anyopaque, from: u64, into: [*]u64, size: usize, got: *usize) i32;
extern fn GetModuleHandleA(name: [*:0]const u8) ?*anyopaque;
extern fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) ?*anyopaque;
extern fn RtlCaptureContext(ctx: *Context) void;
extern fn RtlLookupFunctionEntry(pc: u64, base: *u64, history: ?*anyopaque) ?*anyopaque;
extern fn RtlVirtualUnwind(
    kind: u32, base: u64, pc: u64, entry: *anyopaque, ctx: *Context, data: *?*anyopaque, frame: *u64,
    pointers: ?*anyopaque
) ?*anyopaque;

// ---------------------------------------------------------------- POSIX

const darwin = builtin.os == .macos;
const mips = builtin.arch == "mips64el";
const word = #size_of(usize);

const sig_ill: i32 = 4;
const sig_fpe: i32 = 8;
const sig_segv: i32 = 11;
const sig_bus: i32 = if (darwin or mips) 10 else 7;
const signals = [_]i32{ sig_segv, sig_bus, sig_ill, sig_fpe };
const bus_adraln: i32 = 1;

// SA_SIGINFO | SA_ONSTACK | SA_NODEFER（报的时候又出事要能再进来，见 on_signal）
const action_flags: u32 = siginfo | (if (darwin) 0x1 | 0x10 else 0x08000000 | 0x40000000);
const siginfo: u32 = if (darwin) 0x40 else if (mips) 0x8 else 0x4;

const Handler = *fn (i32, *anyopaque, *anyopaque) void;

// struct sigaction：处理函数、标志的位置按 C 库；掩码留空（全 0），整块比哪个 C 库的都大
const handler_offset: usize = if (builtin.libc == "bionic" or (mips and builtin.libc == "glibc")) word else 0;
const flags_offset: usize = if (darwin) 12
    else if (builtin.libc == "bionic" or (mips and builtin.libc == "glibc")) 0
    else if (builtin.arch == "s390x" and builtin.libc == "glibc") 12
    else word + 128;
const Action = struct {
    words: [48]usize = #zero([48]usize),

    fn set(self: *Action, handler: Handler, flags: u32) void {
        const bytes = &self.words as [*]u8;
        ((bytes + handler_offset) as *usize).* = #int_from_ptr(handler);
        ((bytes + flags_offset) as *u32).* = flags;
    }
};

const has_signals = builtin.os == .linux or darwin;

// 往读的一头已经关了的管道里写：默认是 SIGPIPE 悄悄杀掉整个进程（起了子进程、往它标准输入写的都会碰上）。
// 装一个什么都不做的，写的那句拿到 error.broken_pipe。不用 SIG_IGN：它会传给起的子进程，处理函数不会。
// 自己的标准输出断了（程序 | head）照旧安静地死：streams.bsl 认出来再按默认的来一次。起它的人让它别理的不动
fn keep_on_broken_pipe() void {
    streams.when_closed = die_of_broken_pipe;
    if (!has_signals) return;
    var old = Action{};
    if (bs_signal_set(sig_pipe, on_broken_pipe, sa_restart, &old)) bs_signal_put(sig_pipe, &old);
}

fn on_broken_pipe(sig: i32, info: *anyopaque, ctx: *anyopaque) void { _ = sig; _ = info; _ = ctx; }

// 标准输出的那一头关了：照 SIGPIPE 默认的样子结束（shell 里是 141）；Windows 没有信号，退出码一样
fn die_of_broken_pipe() void {
    if (has_signals) {
        var act = Action{}; // SIG_DFL
        if (sigaction(sig_pipe, &act, null) == 0) _ = raise(sig_pipe);
    }
    _exit(128 + sig_pipe);
}

const sig_pipe: i32 = 13;
const sa_restart: u32 = if (darwin) 0x2 else 0x10000000;
extern fn raise(sig: i32) i32;

// 别的模块装信号处理函数也经这里（std.sys.signals；运行时的模块不引别的包，所以是 C 的接口）：struct sigaction 的布局只认一次。
// 原来的放进 old；起它的人让它别理这个信号（nohup 的 SIGHUP）时给真
export fn bs_signal_set(sig: i32, handler: Handler, flags: u32, old: *Action) bool {
    if (!has_signals) return false;
    var act = Action{};
    act.set(handler, flags | siginfo); // 处理函数收三个参数
    if (sigaction(sig, &act, old) != 0) return false;
    return ((&old.words as [*]u8 + handler_offset) as *usize).* == 1; // SIG_IGN
}

export fn bs_signal_put(sig: i32, old: *const Action) void {
    if (has_signals) _ = sigaction(sig, old, null);
}

// siginfo：si_code 在第三个 int（MIPS 是第二个）；si_addr 在 Linux 64 位的 16、32 位的 12，Darwin 的 24
const code_offset: usize = if (mips) 4 else 8;
const addr_offset: usize = if (darwin) 24 else if (word == 8) 16 else 12;

// ucontext 里出事时的寄存器（字节偏移，-1 是没有）：sp、pc、帧指针、返回地址寄存器；kind 是按帧指针怎么往回走：
//   above：帧指针指着 { 上一个 fp, 返回地址 }（x86_64、AArch64、i686；32 位 ARM 的 ARM 状态下 LLVM 的 r11 也是）
//   below：帧指针指着保存区的上沿（RISC-V、LoongArch：ra 在 fp - 8、上一个 fp 在 fp - 16）
//   backchain：回链——0(sp) 是上一帧的栈顶，返回地址存在上一帧里第 ra_slot 个字（PPC64 的 16(sp)、s390x 的 r14 那格 112(sp)）；
//     出事时常在入口，先看 LR（s390x 的 r14）
//   cfi：按 .eh_frame 从出事时的 pc、sp、fp、ra 起算（MIPS 不链 C 库时：std.crt 的展开器跨不过内核的信号蹦床，crt 给 bs_eh_backtrace）
//   none：不按帧指针走（MIPS 链 glibc 时：libgcc 的展开器自己跨过信号帧）
const Walk = enum { above, below, backchain, cfi, none };
const Regs = struct {
    sp: isize,
    pc: isize = -1,
    fp: isize = -1,
    lr: isize = -1,
    walk: Walk = .none,
    ra_slot: usize = 2,
    align: usize = 16
};
// Linux：uc_flags、uc_link、uc_stack 以后，x86_64 这类直接是 mcontext；AArch64 这类先有 128 字节的掩码区，mcontext 再按 16 对齐
const regs: Regs = if (darwin and builtin.arch == "aarch64")
    .{ .sp = 264, .pc = 272, .fp = 248, .lr = 256, .walk = .above } // 经 uc_mcontext 指针（__es 16 字节，再是 x0..x28、fp、lr、sp、pc）
else if (darwin) .{ .sp = 72, .pc = 144, .fp = 64, .walk = .above } // 经 uc_mcontext 指针（__es 16 字节，再是 __ss）
else if (builtin.arch == "x86_64") .{ .sp = 40 + 15 * 8, .pc = 40 + 16 * 8, .fp = 40 + 10 * 8, .walk = .above } // REG_RSP、REG_RIP、REG_RBP
else if (builtin.arch == "aarch64") .{
    .sp = 176 + 256,
    .pc = 176 + 264,
    .fp = 176 + 8 + 29 * 8,
    .lr = 176 + 8 + 30 * 8,
    .walk = .above
} // fault_address、x[0..30]、sp、pc
else if (builtin.arch == "riscv64") .{
    .sp = 176 + 2 * 8,
    .pc = 176,
    .fp = 176 + 8 * 8,
    .lr = 176 + 8,
    .walk = .below
} // pc、x1..x31：ra 是 x1、sp 是 x2、s0 是 x8
else if (builtin.arch == "loongarch64") .{
    .sp = 176 + 8 + 3 * 8,
    .pc = 176,
    .fp = 176 + 8 + 22 * 8,
    .lr = 176 + 8 + 8,
    .walk = .below
} // pc、r0..r31：ra 是 r1、sp 是 r3、fp 是 r22
else if (builtin.arch == "powerpc64le") .{
    .sp = 168 + 64 + 8,
    .pc = 168 + 64 + 32 * 8,
    .fp = 168 + 64 + 8,
    .lr = 168 + 64 + 36 * 8,
    .walk = .backchain
} // gp_regs：r1、NIP、LNK
// s390x：psw（mask、addr）以后 r0..r15：r15 是 sp、r14 是返回地址；fp 给 r1（栈溢出常出在序言里存回链那条：r15 已经减了、r1 还是调用方的栈顶）
else if (builtin.arch == "s390x") .{
    .sp = 40 + 16 + 15 * 8,
    .pc = 40 + 8,
    .fp = 40 + 16 + 1 * 8,
    .lr = 40 + 16 + 14 * 8,
    .walk = .backchain,
    .ra_slot = 14,
    .align = 8
}
// MIPS：sc_regs[32]（$29 sp、$30 fp、$31 ra）、sc_fpregs[32]、hi / lo 八个以后是 pc
else if (mips) .{
    .sp = 40 + 29 * 8,
    .pc = 40 + 64 * 8 + 8 * 8,
    .fp = 40 + 30 * 8,
    .lr = 40 + 31 * 8,
    .walk = if (builtin.libc == "none") .cfi else .none
}
else if (builtin.arch == "armv7") .{
    .sp = 20 + 12 + 13 * 4,
    .pc = 20 + 12 + 15 * 4,
    .fp = 20 + 12 + 11 * 4,
    .lr = 20 + 12 + 14 * 4,
    .walk = .above
} // trap_no、error_code、oldmask，r0..r15
else if (builtin.arch == "i686") .{ .sp = 20 + 7 * 4, .pc = 20 + 14 * 4, .fp = 20 + 6 * 4, .walk = .above } // gs fs es ds edi esi ebp esp … eip
else .{ .sp = -1 };

fn read_reg(uc: *anyopaque, offset: isize) usize {
    if (offset < 0) return 0;
    // Darwin 的 ucontext 里是 mcontext 的指针（第 48 字节）
    const at = uc as [*]const u8;
    const base = if (darwin) #ptr_from_int([*]const u8, ((at + 48) as *const usize).*) else at;
    return ((base + offset as usize) as *const usize).*;
}

fn write_reg(uc: *anyopaque, offset: isize, value: usize) void {
    if (offset < 0) return;
    const at = uc as [*]u8;
    const base = if (darwin) #ptr_from_int([*]u8, ((at + 48) as *const usize).*) else at;
    ((base + offset as usize) as *usize).* = value;
}

// 跳到了不能执行的地址上（经函数指针调了坏地址：出事的地址就是 pc）：那里没有代码、没有展开信息，被跳过去的那一层也还没建帧，
// 是谁跳的不在帧指针的链上。把这份上下文改回“正在调用的那条指令上”——返回地址 x86 是 call 刚压在栈顶的那个（弹掉），
// 别的架构在返回地址寄存器里；pc 给返回地址减一（落在调用的那条指令里：展开信息、行号都按它查）。之后经展开器跨信号帧、
// 按帧指针、按回链、按 .eh_frame 走的都从跳的那个函数起，不用各写一遍。处理完就退出，不回这份上下文。改了给 true
fn back_to_caller(uc: *anyopaque, addr: usize) bool {
    if (regs.pc < 0) return false;
    const pc = read_reg(uc, regs.pc);
    // s390x 报的出事地址只到页
    const there = if (builtin.arch == "s390x") addr == pc & ~(4095 as usize) else addr == pc;
    if (!there) return false;
    const x86 = builtin.arch == "x86_64" or builtin.arch == "i686";
    const sp = read_reg(uc, regs.sp);
    if (x86 and (sp == 0 or (sp & (word - 1)) != 0)) return false;
    const ret = if (x86) #ptr_from_int(*const usize, sp).* else read_reg(uc, regs.lr);
    if (ret < 4096 or ret == pc) return false; // 返回地址也是坏的（没经调用跳过来的）：照旧
    if (x86) write_reg(uc, regs.sp, sp + word);
    write_reg(uc, regs.pc, ret - 1);
    return true;
}

threadlocal var in_crash = false; // 这个线程正在报崩溃

fn on_signal(sig: i32, info: *anyopaque, uc: *anyopaque) void {
    // 报的时候又出事（栈不够、读调试信息出错）：SA_NODEFER 让它再进来，直接按崩溃退出——打了的那部分留着，退出码还是 102（不然内核杀掉是 139）
    if (in_crash) _exit(102);
    in_crash = true;
    turn.take();
    const bytes = info as [*]const u8;
    const code = ((bytes + code_offset) as *const i32).*;
    const addr = ((bytes + addr_offset) as *const usize).*;
    const sp = read_reg(uc, regs.sp);
    var what: Buffer = .{};
    // 不对齐的访存（MIPS 这些不容忍的架构；qemu-user 不像内核那样代为模拟）：地址常在栈上，别报成栈溢出。
    // 还要看地址真的不对齐：macOS 上线程碰到栈的保护页也报 SIGBUS / BUS_ADRALN（地址是对齐的）
    if (sig == sig_bus and code == bus_adraln and (addr & 7) != 0) {
        what.text("misaligned memory access at address ");
        what.hex(addr);
    } else if ((sig == sig_segv or sig == sig_bus) and sp != 0 and addr +% 65536 > sp and addr < sp +% 65536) {
        what.text(overflowed);
    } else if (sig == sig_segv) {
        what.text("access violation at address ");
        what.hex(addr);
        what.mark(addr, #size_of(usize));
        // 不成样子的地址内核不给出来（x86-64 报 0）：看寄存器里有没有记号
        if (addr == 0 and builtin.arch == "x86_64" and !darwin) for i in [0..16) {
            const held = read_reg(uc, 40 + i as isize * 8);
            if (!is_mark(held)) continue;
            what.mark(held, 8);
            break;
        }
    } else if (sig == sig_bus) {
        what.text("bus error at address ");
        what.hex(addr);
    } else if (sig == sig_ill) {
        what.text("illegal instruction");
    } else {
        what.text("arithmetic exception (signal ");
        what.number(sig as u64);
        what.text(")");
    }
    streams.dump_capture(); // 这个测试到出事为止的输出
    bs_crash_header(what.end_z(), bs_current_test());
    var deep: frames.Deep = .{};
    // 经信号帧往上走到出事的函数；s390x 不走展开器：信号帧的回链接着出事时的 r15，栈溢出时它在保护页里，读它又出事（qemu 11 上
    // 每次都这样），直接按回链从出事时的上下文走（walk_frames）
    const called = (sig == sig_segv or sig == sig_bus) and back_to_caller(uc, addr);
    if (builtin.arch != "s390x") frames.capture_deep(&deep);
    // 展开器没跨过信号帧：出事的 PC 不在里面，改按帧指针从出事时的上下文走。跨过了但停在出事的 PC 上的也一样
    // （跳到了坏地址上：那里没有展开信息，展开器走不下去）
    if (regs.walk != .none) {
        const fault = read_reg(uc, regs.pc);
        var crossed = false;
        for pc in deep.pcs[0 .. #max(#min(deep.total, 32), 1) - 1] { crossed = crossed or pc -% 1 == fault; }
        if (!crossed) {
            var other: frames.Deep = .{};
            walk_frames(uc, &other, addr, called);
            if (other.total != 0) deep = other;
        }
    }
    print_crash_frames(&deep);
    _exit(102);
}

// 按帧指针往上走（debug 档的函数都留着帧指针）：第一个是出事的那条指令，往后是一层层的返回地址；栈往高处长、一帧不超过 16 MB，
// 对不上就停（读到坏地址时崩溃处理再进来一次，按 in_crash 直接退出，打了的那些留着）。
// called：上下文是 back_to_caller 改过的（停在一条调用上：这个函数的帧建好了，返回地址寄存器里是它调出去的那个、不是它自己的）
fn walk_frames(uc: *anyopaque, to: *frames.Deep, addr: usize, called: bool) void {
    if (regs.walk == .cfi) {
        _ = bs_eh_backtrace(
            cfi_frame, to, read_reg(uc, regs.pc), read_reg(uc, regs.sp), read_reg(uc, regs.fp), read_reg(uc, regs.lr)
        );
        return;
    }
    var fp = read_reg(uc, regs.fp);
    // s390x：不是序言里出的事时，从自己这一帧的回链起（0(r15) 是调用方的栈顶）
    if (builtin.arch == "s390x") {
        const sp = read_reg(uc, regs.sp);
        if (called) {
            fp = sp; // 自己的返回地址存在调用方那一帧里：从自己这一帧的回链起
        } else if (!(addr +% 4096 > sp and addr < sp +% 4096) and sp != 0) {
            fp = #ptr_from_int(*const usize, sp).*;
        }
    }
    _ = to.add(read_reg(uc, regs.pc) + 1); // 同返回地址的写法（符号化统一减一）
    const far: usize = 1 << 24;
    if (regs.walk == .backchain) { // 出事时常在函数入口（栈溢出：stdu 还没建好自己的帧），返回地址在 LR 里；往后沿回链
        const lr = if (called) 0 else read_reg(uc, regs.lr);
        if (lr != 0) _ = to.add(lr);
        while (fp != 0 and (fp & (regs.align - 1)) == 0) {
            const next = #ptr_from_int(*const usize, fp).*;
            if (next <= fp or next - fp > far) break;
            const ra = #ptr_from_int([*]const usize, next)[regs.ra_slot];
            if (ra == 0 or !to.add(ra)) break;
            fp = next;
        }
        return;
    }
    while (fp != 0 and (fp & (word - 1)) == 0) {
        const f = #ptr_from_int([*]const usize, if (regs.walk == .below) fp - 16 else fp);
        const next = f[0];
        const ra = f[1];
        if (ra == 0 or !to.add(ra)) break;
        if (next <= fp or next - fp > far) break;
        fp = next;
    }
}

// 按 .eh_frame 走（Walk.cfi）：第一个是出事的那条指令（同返回地址的写法加一，符号化统一减一），往后是返回地址
fn cfi_frame(ctx: *anyopaque, data: ?*anyopaque) i32 {
    const to = data.! as *frames.Deep;
    return if (to.add(_Unwind_GetIP(ctx) + (if (to.total == 0) 1 else 0))) 0 else 1;
}

extern fn bs_eh_backtrace(
    callback: *fn (*anyopaque, ?*anyopaque) i32, data: ?*anyopaque, pc: usize, sp: usize, fp: usize, ra: usize
) i32;
extern fn _Unwind_GetIP(ctx: *anyopaque) usize;
extern fn sigaction(sig: i32, act: ?*const Action, old: ?*Action) i32;

// 宿主目标的诊断入口。保留代码生成器与 C 钩子的 ABI。bs_panic 负责调用栈、调试器停止、
// 测试中的非局部退出与进程终止；不在信号处理器或栈溢出处理器里构造这些消息。
import builtin;
import .output.{Buffer};
import .streams;
import .trace;
import .turn;
import .crash;
import .last_words;

extern fn bs_debugger_present() bool;
extern fn __llvm_profile_write_file() i32; // 覆盖率 / PGO 的计数（profile 运行时的；只在 builtin.counters 的构建里引用）
extern fn TerminateProcess(process: *anyopaque, code: u32) i32;
extern fn GetCurrentProcess() *anyopaque;
extern fn _exit(code: i32) noreturn;

// 运行器登记（std.diag.runner）：panic 时调 test_abort，这个线程在跑测试就切回运行器（不返回）、这个测试算失败；
// 崩溃报告调 test_name 拿正在跑的测试。没登记的（普通程序、模糊测试）就是不在测试里
pub var test_abort: ?*fn () void = null;
pub var test_name: ?*fn () ?[*:0]const u8 = null;
pub var fuzz_abort: ?*fn () noreturn = null; // diag.fuzz 设：panic 交给 libFuzzer（abort，它存下触发的输入）

// C 的崩溃处理打出正在跑的测试
export fn bs_current_test() ?[*:0]const u8 {
    const name = test_name ?? return null;
    return name();
}

// panic、崩溃一开始就立上，不再放下：从这以后别的模块不该再去拿自己的锁。出事的那一刻这个线程可能正拿着某把锁
// （堆的调用点统计 std.core.mem.owners：打调用栈要内存，又进到它里面等自己手里的锁——i686、armv7 上卡满过 CI 的 90 分钟）；
// 跑测试时 panic 切回运行器、进程接着跑，那把锁也再没人放
var failing: bool = false;

export fn bs_failing() bool {
    return #atomic_load(&failing, .relaxed);
}

// 这次 panic 的话：调试器停下时读它（std.diag.debugger 的 Debugger.fault）。优化过的构建里 bs_panic 的 msg 参数
// 停下时常常已经读不到了，全局变量总在；@export 是为了没人读它也留着
@export("bs_panic_message")
var panic_message: ?[*:0]const u8 = null;

// panic：消息和位置、调用栈，调试器挂着就停；在跑测试切回运行器，不然把攒着的输出写出去，退出码 101
export fn bs_panic(msg: [*:0]const u8, file: [*:0]const u8, line: i32) noreturn {
    turn.take();
    panic_message = msg;
    bs_panic_header(msg, file, line);
    crash.panic_stack();
    streams.flush_stderr();
    bs_stop_in_debugger();
    if (test_abort) |back| { turn.pass(); back(); }
    streams.dump_capture();
    if (fuzz_abort) |stop| stop();
    exit_now(101);
}

// panic、崩溃以后退出：写出 C 的流、覆盖率的数据，再 _exit——不跑 atexit 和 C++ 的静态析构：别的线程这时还在跑，
// 析构它们正用着的东西会卡住或者崩（2026-12-13：用例运行器里编运行时的线程 panic，exit 析构 LLVM 的线程池、join 它的工作线程，
// 另一个线程正在进程内的 lld 里等这个池，整个进程卡了五个多小时）。同 Zig 的 panic（abort）、Rust 的 panic=abort 不跑析构；
// 用 _exit 不用 _Exit：TSan 拦 _exit（报过竞争时退出码改成 66）。Windows 用 TerminateProcess（DLL 的卸载也不跑）
export fn bs_exit_now(code: i32) noreturn {
    exit_now(code);
}

fn exit_now(code: i32) noreturn {
    streams.flush_all();
    last_words.speak();
    if (builtin.counters) _ = __llvm_profile_write_file(); // 它平时在 atexit 里写，这里不跑 atexit
    if (builtin.os == .windows) {
        _ = TerminateProcess(GetCurrentProcess(), code as u32);
        unreachable;
    }
    _exit(code);
}

// 断点留在有名字的独立函数内，调用栈可以回到 panic 或断言失败的位置。
@inline(.never)
export fn bs_stop_in_debugger() void {
    if (bs_debugger_present()) #breakpoint();
}

// 整屏的终端程序登记的：打报告以前先把终端还原（std.io.terminal），不然话写在马上要扔掉的那张画面上。只叫一次
var before_report: ?*fn () void = null;

export fn bs_before_report(f: ?*fn () void) void {
    before_report = f;
}

fn announce() void {
    #atomic_store(&failing, true, .relaxed);
    last_words.listen();
    streams.flush_stdout();
    const f = before_report ?? return;
    before_report = null;
    f();
    streams.flush_stdout();
}

// 头部在抓栈前输出，即使展开或符号化中途失败也保留原始位置。
export fn bs_panic_header(msg: [*:0]const u8, file: [*:0]const u8, line: i32) void {
    announce();
    var out: Buffer = .{};
    out.text("panic: ");
    out.string(msg);
    if (line != 0) { // 运行时自己报的（分配器认出放了两回）没有位置：看下面的栈
        out.text("\n    at ");
        out.string(file);
        out.byte(':');
        out.signed_number(line);
    }
    out.byte('\n');
    out.flush();
}

export fn bs_crash_header(what: [*:0]const u8, running: ?[*:0]const u8) void {
    announce();
    var out: Buffer = .{};
    out.text("crash: ");
    out.string(what);
    out.byte('\n');
    if (running != null) {
        out.text("    in test \"");
        out.string(running);
        out.text("\"\n");
    }
    out.flush();
}

pub fn report_error(e: u16, names: ?[*]const [*:0]const u8) i32 {
    trace.print(e, names);
    return 1;
}

// main 交出了错误
export fn bs_report_error(e: u16, names: ?[*]const [*:0]const u8) i32 {
    last_words.listen();
    defer last_words.speak();
    return report_error(e, names);
}

export fn bs_panic_index(i: usize, len: usize, file: [*:0]const u8, line: i32) noreturn {
    var msg: Buffer = .{};
    msg.text("index ");
    msg.number(i);
    msg.mark(i, #size_of(usize));
    msg.text(" is out of bounds for length ");
    msg.number(len);
    msg.mark(len, #size_of(usize));
    bs_panic(msg.end_z(), file, line);
}

// x as Op，x 不是哪个成员的值。size：x 几个字节；is_signed 的按有符号的写
export fn bs_panic_enum(
    x: u64, size: u32, is_signed: bool, name: [*:0]const u8, file: [*:0]const u8, line: i32
) noreturn {
    var msg: Buffer = .{};
    if (is_signed) msg.signed_number(#bit_cast(i64, x)) else msg.number(x);
    msg.mark(x, size);
    msg.text(" is not a value of the enum ");
    msg.string(name);
    bs_panic(msg.end_z(), file, line);
}

// 250 + 10 放不进 u8、300 as u8：编译器给两个数（扩到 64 位）和怎么算的（selfhost/llvm/ops.bsl 的 too_big）
export fn bs_panic_too_big(a: u64, b: u64, kind: u32, file: [*:0]const u8, line: i32) noreturn {
    var msg: Buffer = .{};
    const how = #trunc(u8, kind);
    const one: Fn(u64) void = |x| => if (kind & 0x100 != 0) msg.signed_number(#bit_cast(i64, x)) else msg.number(x);
    msg.text(if (how == 'c') "integer cast: " else "integer overflow: ");
    if (how == 'n') msg.text("-(");
    one(a);
    if (how == 'n') msg.byte(')');
    if (how != 'n' and how != 'c') {
        msg.byte(' ');
        msg.byte(how);
        msg.byte(' ');
        one(b);
    }
    const into: Fn() void = || => {
        msg.byte(if (kind & 0x200 != 0) 'i' else 'u');
        if (kind & 0x400 != 0) msg.text("size") else msg.number(kind >> 16 & 0xff);
    };
    msg.text(" doesn't fit in ");
    into();
    if (how == 'c' and kind >> 24 == (kind >> 16 & 0xff)) { // 一样宽，差的是符号
        msg.text(" ('#bit_cast(");
        into();
        msg.text(", x)' keeps the bits)");
    } else if (how == 'c') msg.text(" ('#trunc(T, x)' cuts the high bits)");
    bs_panic(msg.end_z(), file, line);
}

// xs[^n]、xs[^n..]：n 比长度大
export fn bs_panic_from_end(n: usize, len: usize, file: [*:0]const u8, line: i32) noreturn {
    var msg: Buffer = .{};
    msg.text("index ^");
    msg.number(n);
    msg.text(" is out of bounds for length ");
    msg.number(len);
    bs_panic(msg.end_z(), file, line);
}

export fn bs_panic_slice(lo: usize, hi: usize, len: usize, file: [*:0]const u8, line: i32) noreturn {
    var msg: Buffer = .{};
    msg.text("slice [");
    msg.number(lo);
    msg.text("..");
    msg.number(hi);
    msg.text("] is out of bounds for length ");
    msg.number(len);
    bs_panic(msg.end_z(), file, line);
}

export fn bs_panic_bytes(ptr: [*]const u8, len: usize, file: [*:0]const u8, line: i32) noreturn {
    var msg: Buffer = .{};
    msg.text(ptr[0..#min(len, msg.bytes.len - 1)]);
    bs_panic(msg.end_z(), file, line);
}

export fn bs_panic_unwrap(name: [*]const u8, len: usize, file: [*:0]const u8, line: i32) noreturn {
    var msg: Buffer = .{};
    msg.text("'.!' got error.");
    msg.text(name[0..#min(len, 200)]);
    trace.print(null, null);
    bs_panic(msg.end_z(), file, line);
}

export fn bs_panic_same_len(a: usize, b: usize, file: [*:0]const u8, line: i32) noreturn {
    var msg: Buffer = .{};
    msg.text("the sequences of the loop have different lengths (");
    msg.number(a);
    msg.text(" and ");
    msg.number(b);
    msg.text(")");
    bs_panic(msg.end_z(), file, line);
}

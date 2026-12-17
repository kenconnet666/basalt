// 宿主目标的诊断入口。保留代码生成器与 C 钩子的 ABI。bs_panic 负责调用栈、调试器停止、
// 测试中的非局部退出与进程终止；不在信号处理器或栈溢出处理器里构造这些消息。
import .output.{Buffer};
import .streams;
import .trace;
import .coro;

extern fn bs_debugger_present() bool;

// 断点留在有名字的独立函数内，调用栈可以回到 panic 或断言失败的位置。
@inline(.never)
export fn bs_stop_in_debugger() void {
    if (bs_debugger_present()) #breakpoint();
}

extern fn bs_panic(msg: [*:0]const u8, file: [*:0]const u8, line: i32) noreturn;

// 头部在抓栈前输出，即使展开或符号化中途失败也保留原始位置。
export fn bs_panic_header(msg: [*:0]const u8, file: [*:0]const u8, line: i32) void {
    streams.flush_stdout();
    var out: Buffer = .{};
    out.text("panic: ");
    out.string(msg);
    out.text("\n    at ");
    out.string(file);
    out.byte(':');
    out.signed_number(line);
    out.byte('\n');
    out.flush();
}

export fn bs_crash_header(what: [*:0]const u8, test_name: ?[*:0]const u8) void {
    streams.flush_stdout();
    var out: Buffer = .{};
    out.text("crash: ");
    out.string(what);
    out.byte('\n');
    if (test_name != null) {
        out.text("    in test \"");
        out.string(test_name);
        out.text("\"\n");
    }
    out.flush();
}

pub fn report_error(e: u16, names: ?[*]const [*:0]const u8) i32 {
    trace.print(e, names);
    return 1;
}

export fn bs_report_error(e: u16, names: ?[*]const [*:0]const u8) i32 {
    return report_error(e, names);
}

// 崩溃处理只在帧还活着时传入指针，热重载和没有挂起任务的线程传 null。
export fn bs_print_async_stack(cur: ?[*]const u8) void {
    if (cur != null) coro.print(cur);
}

export fn bs_panic_index(i: usize, len: usize, file: [*:0]const u8, line: i32) noreturn {
    var msg: Buffer = .{};
    msg.text("index ");
    msg.number(i);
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

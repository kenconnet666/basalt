//*
basalt fuzz 的程序：libFuzzer 起头时、每来一份输入时调这里（编译器生成的 LLVMFuzzerInitialize、LLVMFuzzerTestOneInput 转过来）。
要有系统的运行时；从字节切出参数的在 fuzz.bsl，没有系统的目标也能用。
*//

import std.core.c;
import ..runtime;
import ..runtime.test_alloc;
import ..runtime.streams;

extern fn bs_trace_reset() void;
extern fn abort() noreturn;
extern fn bs_rt_init(argc: i32, argv: ?[*][*:0]const u8) void;
extern fn bs_test_init() void;

// 生成的 LLVMFuzzerInitialize 转过来：初始化进程，panic 交给 libFuzzer；同测试一样固定哈希的种子
export fn bs_fuzz_init(argc: *i32, argv: *?[*][*:0]const u8) i32 {
    runtime.fuzz_abort = abort;
    bs_rt_init(argc.*, argv.*);
    bs_test_init();
    return 0;
}

// libFuzzer 每轮输入共用一个进程。清掉上一轮错误，检查全局测试分配器后再通知它保存输入。
export fn bs_fuzz_one(
    run: *fn ([*]const u8, usize) u16, data: [*]const u8, size: usize, names: ?[*]const [*:0]const u8
) i32 {
    bs_trace_reset();
    const err = run(data, size);
    const leaked = test_alloc.finish_input();
    if (err != 0) {
        if (names != null) {
            if (c.span(names[err]) != "expect_failed") _ = runtime.report_error(err, names);
        }
    }
    if (err != 0 or leaked) {
        streams.flush_stdout();
        streams.flush_stderr();
        abort();
    }
    return 0;
}

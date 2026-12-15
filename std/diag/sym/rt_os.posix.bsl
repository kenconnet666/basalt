// rt.bsl 的系统部分：Linux、macOS 的栈由 std.diag.runtime.frames 经 _Unwind_Backtrace 抓取，这里不展开

pub fn os_unwind(ctx: [*]const u8, pcs: [*]usize, max: u32) u32 {
    _ = ctx;
    _ = pcs;
    _ = max;
    return 0;
}

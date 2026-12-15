// rt.bsl 的系统部分：Linux、macOS 上栈展开仍由运行时自己做（libbacktrace / _Unwind_Backtrace），这里不展开

pub fn os_unwind(ctx: [*]const u8, pcs: [*]usize, max: u32) u32 {
    _ = ctx;
    _ = pcs;
    _ = max;
    return 0;
}

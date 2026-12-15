// 符号化的系统部分（symbolizer.bsl 用）：Windows

extern fn GetModuleHandleW(name: ?*anyopaque) ?*anyopaque;

// 主程序映像在内存里的基址
pub fn os_main_base() ?u64 {
    const h = GetModuleHandleW(null) orelse return null;
    return #int_from_ptr(h) as u64;
}

// 符号化的系统部分（symbolizer.bsl 用）：Linux、安卓（macOS 是 Mach-O、不走这条）

const DlInfo = struct { addr: usize, name: [*]const u8 };

extern fn dl_iterate_phdr(cb: *fn (*DlInfo, usize, *usize) i32, data: *usize) i32;

fn first(info: *DlInfo, size: usize, data: *usize) i32 {
    _ = size;
    data.* = info.addr;
    return 1; // 第一项就是主程序
}

// 主程序的加载偏移（不是 PIE 的是 0）；和 Windows 的 os_main_base 一样是“地址减它得到文件里的地址”
pub fn os_main_base() ?u64 {
    var bias: usize = 0;
    if (dl_iterate_phdr(first, &bias) == 0) return null;
    return bias as u64;
}

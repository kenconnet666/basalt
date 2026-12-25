// std.io 的几份 Windows 实现共用、只有 Windows 有的（build.md 第 1 节：只属于一个平台的放进只有那一份的模块，不混进几份共同的接口）

// 子进程已经结束了：拿退出码、关掉进程和作业的句柄（process_os.windows.bsl、事件版的 IOCP 都用）
pub fn finish_windows(c: *Child) u32 {
    const h = #ptr_from_int(*anyopaque, c.handle as usize);
    var code: u32 = 255;
    _ = GetExitCodeProcess(h, &code);
    if (c.terminal) |t| t.end();
    c.terminal = null;
    _ = CloseHandle(h);
    _ = CloseHandle(#ptr_from_int(*anyopaque, c.job as usize));
    return code;
}

extern fn GetExitCodeProcess(h: ?*anyopaque, code: *u32) i32;
extern fn CloseHandle(h: ?*anyopaque) i32;

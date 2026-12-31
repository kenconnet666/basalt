// std.io 的几份 Windows 实现共用、只有 Windows 有的（build.md 第 1 节：只属于一个平台的放进只有那一份的模块，不混进几份共同的接口）

// 子进程已经结束了：拿退出码、关掉进程和作业的句柄（process_os.windows.bsl、事件版的 IOCP 都用）
pub fn finish_windows(c: *Child) u32 {
    const h = #ptr_from_int(*anyopaque, c.handle as usize);
    var code: u32 = 255;
    _ = GetExitCodeProcess(h, &code);
    if (c.terminal) |t| t.end();
    c.terminal = null;
    _ = CloseHandle(h);
    tie_job(c.job, false); // 它自己结束的：它留下的后台进程不算
    _ = CloseHandle(#ptr_from_int(*anyopaque, c.job as usize));
    return code;
}

/// on：作业的句柄一关（这个进程没了，被强行结束的也算），里面的进程都结束；自己要脱开的后台进程（spawn_detached）脱得开
pub fn tie_job(job: i64, on: bool) void {
    var x: JobLimits = .{ .flags = if (on) 0x2000 | 0x800 else 0 }; // KILL_ON_JOB_CLOSE | BREAKAWAY_OK
    _ = SetInformationJobObject(#ptr_from_int(*anyopaque, job as usize), 9, &x, #size_of(JobLimits) as u32);
}

// JOBOBJECT_EXTENDED_LIMIT_INFORMATION：只用 flags，别的都是 0
const JobLimits = struct {
    times: [2]i64 = #splat([2]i64, 0),
    flags: u32 = 0,
    working_set: [2]usize = #splat([2]usize, 0),
    processes: u32 = 0,
    affinity: usize = 0,
    priority: u32 = 0,
    scheduling: u32 = 0,
    io: [6]u64 = #splat([6]u64, 0),
    memory: [4]usize = #splat([4]usize, 0),
};

extern fn SetInformationJobObject(job: ?*anyopaque, kind: i32, info: *const JobLimits, size: u32) i32;
extern fn GetExitCodeProcess(h: ?*anyopaque, code: *u32) i32;
extern fn CloseHandle(h: ?*anyopaque) i32;

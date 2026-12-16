// 调试会话可以在进程启动后才建立或结束。断言、panic 和测试调度都查询当前状态，不缓存。
import builtin;
import .descriptors;

extern fn IsDebuggerPresent() i32;
extern fn close(fd: i32) i32;
extern fn getpid() i32;
extern fn proc_pidinfo(pid: i32, flavor: i32, arg: u64, info: *ShortInfo, size: i32) i32;

// Darwin <sys/proc_info.h> 的 proc_bsdshortinfo。只读进程标志，不依赖内核的 kinfo_proc。
const ShortInfo = struct { ids: [4]u32, name: [16]u8, flags: u32, rest: [7]u32 };

pub fn attached() bool {
    if (builtin.os == .windows) {
        return IsDebuggerPresent() != 0;
    } else if (descriptors.darwin) {
        if (#size_of(ShortInfo) != 64 or #offset_of(ShortInfo, "flags") != 32) #compile_error("unexpected proc_bsdshortinfo layout");
        const short_info = 13; // PROC_PIDT_SHORTBSDINFO
        const traced: u32 = 2; // PROC_FLAG_TRACED
        var info: ShortInfo = undefined;
        const size = #size_of(ShortInfo) as i32;
        return proc_pidinfo(getpid(), short_info, 0, &info, size) == size and (info.flags & traced) != 0;
    } else if (descriptors.linux) {
        const fd = descriptors.open("/proc/self/status", descriptors.o_cloexec, 0);
        if (fd < 0) return false;
        // TracerPid 是十进制进程号，0 代表没有调试器。跨短读保留行首，长行只取前缀。
        var bytes: [256]u8 = undefined;
        var line: [32]u8 = undefined;
        var used: usize = 0;
        while (true) {
            const n = descriptors.read_retry(fd, &bytes, bytes.len);
            if (n <= 0) { _ = close(fd); return false; };
            for (bytes[0 .. n as usize]) |ch| {
                if (ch == '\n') {
                    if (used >= 10 and line[0..10] == "TracerPid:") {
                        for (line[10..used]) |c| {
                            if (c != ' ' and c != '\t') { const exit_value: bool = c >= '1' and c <= '9'; _ = close(fd); return exit_value; };
                        }
                        _ = close(fd);
                        return false;
                    }
                    used = 0;
                } else if (used < line.len) {
                    line[used] = ch;
                    used += 1;
                }
            }
        }
    } else {
        return false;
    }
}

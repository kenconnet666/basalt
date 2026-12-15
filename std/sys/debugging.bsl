// 调试会话可以在进程启动后才建立或结束。断言、panic 和测试调度都查询当前状态，不缓存。
import builtin;
import .descriptors;

extern fn IsDebuggerPresent() i32;
extern fn close(fd: i32) i32;

pub fn attached() bool {
    if (builtin.os == .windows) {
        return IsDebuggerPresent() != 0;
    } else if (descriptors.linux) {
        const fd = descriptors.open("/proc/self/status", descriptors.o_cloexec, 0);
        if (fd < 0) return false;
        defer _ = close(fd);
        // TracerPid 是十进制进程号，0 代表没有调试器。跨短读保留行首，长行只取前缀。
        var bytes: [256]u8 = undefined;
        var line: [32]u8 = undefined;
        var used: usize = 0;
        while (true) {
            const n = descriptors.read_retry(fd, &bytes, bytes.len);
            if (n <= 0) return false;
            for (bytes[0 .. n as usize]) |ch| {
                if (ch == '\n') {
                    if (used >= 10 and line[0..10] == "TracerPid:") {
                        for (line[10..used]) |c| {
                            if (c != ' ' and c != '\t') return c >= '1' and c <= '9';
                        }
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

//*
POSIX 的信号装处理函数：接住 Ctrl+C / kill（std.io.process 的 catch_stop）、前台的子进程跑着时让开（run_foreground）。
struct sigaction 的布局按系统、架构、C 库各不相同，那张表在运行时的崩溃处理里（std.diag.runtime.crash），经它的 C 接口用。
Windows、WASI 没有信号，不调这里。
*//
import builtin;

const darwin = builtin.os == .macos;

pub const hup: i32 = 1; // 终端关了
pub const int: i32 = 2; // Ctrl+C
pub const quit: i32 = 3; // Ctrl+\
pub const term: i32 = 15; // kill 默认发的

const restart: u32 = if (darwin) 0x2 else 0x10000000; // SA_RESTART：被打断的系统调用接着做，不给 EINTR

/// 处理函数：信号的号、siginfo_t、ucontext_t
pub const Handler = *fn (i32, *anyopaque, *anyopaque) void;

/// 原来的处理办法，restore 用
pub const Old = struct {
    words: [48]usize = #zero([48]usize),
    ignored: bool = false, // 起它的人让它别理这个信号（nohup 起的不理 SIGHUP）
};

/// sig 来了就叫 f
pub fn on(sig: i32, f: Handler) Old {
    var old = Old{};
    old.ignored = bs_signal_set(sig, f, restart, &old);
    return old;
}

pub fn restore(sig: i32, old: *const Old) void {
    bs_signal_put(sig, old);
}

extern fn bs_signal_set(sig: i32, f: Handler, flags: u32, old: *Old) bool;
extern fn bs_signal_put(sig: i32, old: *const Old) void;

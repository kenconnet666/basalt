// 终端的系统部分（Linux、macOS、安卓）：termios 关掉回显、按行攒，poll 着等
import builtin;
import std.sys;
import std.sys.posix;
import .index.{Size};

/// 进来以前的 termios，键从哪来、画面往哪去。tty 是另外打开的 /dev/tty（标准输入、输出接着管道），没有是 -1
pub const Before = struct { termios: Termios, from: i32 = 0, to: i32 = 1, tty: i32 = -1 };

const mac = builtin.os == .macos;
// PowerPC、MIPS 的 termios 排得不一样、ioctl 的号也不一样：先不支持
const known = mac or ((builtin.os == .linux or builtin.os == .android)
    and !(builtin.arch in .{
        "powerpc64le", "powerpc64", "powerpc", "mips64el", "mips64", "mipsel", "mips", "sparc64"
    }));

// 照内核的样子（TCGETS）；macOS 是 libSystem 的
const MacTermios = struct { input: u64, output: u64, control: u64, local: u64, chars: [20]u8, speeds: [2]u64 };
const LinuxTermios = struct { input: u32, output: u32, control: u32, local: u32, line: u8, chars: [19]u8 };

fn TermiosT() type {
    return if (mac) MacTermios else LinuxTermios;
}
const Termios = TermiosT();

pub fn os_size() ?Size { return size_of(1); }
pub fn os_size_of(b: *const Before) ?Size { return size_of(b.to); }

fn size_of(fd: i32) ?Size {
    if (comptime !known) return null;
    var s = #zero([4]u16); // 行、列、像素
    const which: usize = if (mac) 0x40087468 else 0x5413; // TIOCGWINSZ
    if (ioctl(fd, which, &s) != 0 or s[0] == 0 or s[1] == 0) return null;
    return .{ .columns = s[1], .rows = s[0] };
}

pub fn os_enter(mouse: bool, tty: bool) !Before {
    _ = mouse;
    if (comptime !known) return error.unsupported;
    var b = Before{ .termios = #zero(Termios) };
    errdefer close_ends(&b);
    if (tty and (isatty(0) != 1 or isatty(1) != 1)) {
        // O_RDWR；没有控制终端的打不开。macOS 的 poll 不认 /dev/tty，按真名开（ttys003）
        const name = if (comptime mac) (if (isatty(2) == 1) ttyname(2) else null) ?? "/dev/tty" else "/dev/tty";
        b.tty = open(name, 2 | posix.o_cloexec);
        if (b.tty < 0) return error.not_a_terminal;
        if (isatty(0) != 1) b.from = b.tty;
        if (isatty(1) != 1) b.to = b.tty;
    }
    if (isatty(b.to) != 1 or !get(b.from, &b.termios)) return error.not_a_terminal;
    var t = b.termios;
    // 输入：不改回车、不去第八位、不认 Ctrl+S / Ctrl+Q；输出照旧（'\n' 还是换到下一行开头）
    t.input &= ~(0x1 | 0x2 | 0x8 | 0x20 | 0x40 | 0x80 | 0x100 | (if (mac) 0x200 else 0x400));
    // 不回显、不攒整行、Ctrl+C 当键给
    t.local &= ~(if (mac) 0x8 | 0x10 | 0x80 | 0x100 | 0x400 else 0x1 | 0x2 | 0x8 | 0x40 | 0x8000);
    t.chars[if (mac) 16 else 6] = 1; // VMIN：有一个字节就给
    t.chars[if (mac) 17 else 5] = 0; // VTIME
    if (!set(b.from, &t)) return error.not_a_terminal;
    return b;
}

pub fn os_leave(b: *const Before) void {
    if (comptime known) _ = set(b.from, &b.termios);
    close_ends(b);
}

fn close_ends(b: *const Before) void { if (b.tty >= 0) _ = close(b.tty); }

/// 画面上的字写出去；走标准输出的不写，给 false
pub fn os_write(b: *const Before, s: []const u8) bool {
    if (b.to == 1) return false;
    var at: usize = 0;
    while (at < s.len) {
        const n = write(b.to, s.ptr + at, s.len - at);
        if (n > 0) at += n as usize else if (posix.errno() != 4) break; // EINTR 再来
    }
    return true;
}

/// 关掉回显以前的 termios
pub const Echo = struct { termios: Termios };

// 不回显，别的照旧（一行一行给、退格能改、Ctrl+C 结束程序）；标准输入不是终端是 null
pub fn os_hush() ?Echo {
    if (comptime !known) return null;
    var b: Echo = undefined;
    if (!get(0, &b.termios)) return null;
    var t = b.termios;
    t.local &= ~0x8; // ECHO
    return if (set(0, &t)) b else null;
}

pub fn os_unhush(b: *const Echo) void {
    if (comptime known) _ = set(0, &b.termios);
}

// 读到的字节放进 buf，等 ms 毫秒（null 一直等）；到时间是 0。窗口变没变每四分之一秒看一次（不装 SIGWINCH 的处理：那是整个进程的）
pub fn os_read(b: *const Before, buf: []u8, ms: ?u32) !usize {
    if (buf.len == 0) return 0;
    const slice = #min(ms ?? 250, 250);
    if (sys.wait_readable(b.from, slice as i32) <= 0) return 0;
    const n = posix.read_retry(b.from, buf.ptr, buf.len);
    if (n <= 0) return error.end_of_stream;
    return n as usize;
}

fn get(fd: i32, t: *Termios) bool {
    return if (comptime mac) tcgetattr(fd, t) == 0 else ioctl(fd, 0x5401, t) == 0; // TCGETS
}

fn set(fd: i32, t: *const Termios) bool {
    return if (comptime mac) tcsetattr(fd, 0, t) == 0 else ioctl(fd, 0x5402, t) == 0; // TCSETS
}

extern fn open(path: [*:0]const u8, flags: i32, ...) i32;
extern fn close(fd: i32) i32;
extern fn ttyname(fd: i32) ?[*:0]const u8;
extern fn write(fd: i32, data: [*]const u8, n: usize) isize;

extern fn ioctl(fd: i32, request: usize, ...) i32;
extern fn tcgetattr(fd: i32, t: *Termios) i32;
extern fn tcsetattr(fd: i32, when: i32, t: *const Termios) i32;
extern fn isatty(fd: i32) i32;

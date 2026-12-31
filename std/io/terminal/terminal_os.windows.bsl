// 终端的系统部分（Windows 的控制台）：打开虚拟终端输入，键就和别处一样是转义序列；读的是 ReadConsoleInputW（能等一会儿、知道窗口变大变小）
import .index.{Size};

/// 进来以前两头的模式
pub const Before = struct { input: u32, output: u32 };

pub fn os_size() ?Size {
    const h = GetStdHandle(0xfffffff5) ?? return null; // STD_OUTPUT_HANDLE
    var info: ScreenInfo = undefined;
    if (GetConsoleScreenBufferInfo(h, &info) == 0) return null;
    return .{ .columns = (info.right - info.left + 1) as u16, .rows = (info.bottom - info.top + 1) as u16 };
}

pub fn os_enter(mouse: bool) !Before {
    const input = GetStdHandle(0xfffffff6) ?? return error.not_a_terminal;
    const output = GetStdHandle(0xfffffff5) ?? return error.not_a_terminal;
    var b: Before = undefined;
    if (GetConsoleMode(input, &b.input) == 0 or GetConsoleMode(output, &b.output) == 0) return error.not_a_terminal;
    // 去掉 PROCESSED_INPUT（Ctrl+C 当键给）、LINE_INPUT、ECHO_INPUT；要鼠标时去掉 QUICK_EDIT（不然拖动是选字）。
    // 加上 WINDOW_INPUT、EXTENDED_FLAGS、VIRTUAL_TERMINAL_INPUT
    const off: u32 = 1 | 2 | 4 | (if (mouse) 0x40 else 0);
    if (SetConsoleMode(input, (b.input & ~off) | 0x8 | 0x80 | 0x200) == 0) return error.not_a_terminal;
    if (SetConsoleMode(output, b.output | 1 | 4) == 0) { // PROCESSED_OUTPUT | VIRTUAL_TERMINAL_PROCESSING
        _ = SetConsoleMode(input, b.input);
        return error.not_a_terminal;
    }
    return b;
}

pub fn os_leave(b: *const Before) void {
    if (GetStdHandle(0xfffffff6)) |h| _ = SetConsoleMode(h, b.input);
    if (GetStdHandle(0xfffffff5)) |h| _ = SetConsoleMode(h, b.output);
}

/// 关掉回显以前输入的模式
pub const Echo = struct { input: u32 };

// 不回显，别的照旧（一行一行给、退格能改、Ctrl+C 结束程序）；标准输入不是终端是 null
pub fn os_hush() ?Echo {
    const h = GetStdHandle(0xfffffff6) ?? return null;
    var mode: u32 = 0;
    if (GetConsoleMode(h, &mode) == 0) return null;
    return if (SetConsoleMode(h, (mode & ~(4 as u32)) | 1 | 2) != 0) .{ .input = mode } else null; // ENABLE_ECHO_INPUT
}

pub fn os_unhush(b: *const Echo) void {
    if (GetStdHandle(0xfffffff6)) |h| _ = SetConsoleMode(h, b.input);
}

threadlocal var high: u16 = 0; // 代理对的前一半先到了

// 读到的字（UTF-8）放进 buf，等 ms 毫秒（null 一直等）；到时间、窗口变了是 0。一次最多等四分之一秒，同 Linux 的那份：
// 伪终端里“窗口变了”的通知可能比新的大小先到，那时查到的还是旧的，一直等下去就再也不知道变过
pub fn os_read(buf: []u8, ms: ?u32) !usize {
    const h = GetStdHandle(0xfffffff6) ?? return error.end_of_stream;
    if (buf.len < 4) return 0;
    if (WaitForSingleObject(h, #min(ms ?? 250, 250)) != 0) return 0;
    var got: [32]Record = undefined;
    var n: u32 = 0;
    // 一个记录最多出三个字节（代理对两个记录四个）
    if (ReadConsoleInputW(h, &got[0], #min(got.len, buf.len / 4) as u32, &n) == 0) return error.end_of_stream;
    var len: usize = 0;
    for *r in got[0 .. n as usize] {
        if (r.kind != 1 or r.down == 0 and r.vk != 0x12) continue; // KEY_EVENT；松开的不算（按着 Alt 敲数字的在松开 Alt 时给字）
        var c = r.char;
        if (c == 0) {
            if (r.vk != 0x20 or r.down == 0) continue; // Ctrl+空格
            buf[len] = 0;
            len += 1;
            continue;
        }
        if (c >= 0xd800 and c < 0xdc00) { high = c; continue; }
        var cp = c as u32;
        if (c >= 0xdc00 and c < 0xe000) cp = 0x10000 + ((high as u32 - 0xd800) << 10) + (c as u32 - 0xdc00);
        for _ in [0..#max(r.repeat, 1)) {
            var one: [4]u8 = undefined;
            const k = text.encode(cp, &one);
            if (len + k > buf.len) return len;
            mem.copy(buf[len..], one[0..k]);
            len += k;
        }
    }
    return len;
}

import std.core.mem;
import std.core.text;

const ScreenInfo = struct {
    columns: i16, rows: i16, x: i16, y: i16, attributes: u16, left: i16, top: i16, right: i16, bottom: i16, most_x: i16,
    most_y: i16
};

// INPUT_RECORD 里的 KEY_EVENT_RECORD；别的种类只看 kind
const Record = struct { kind: u16, pad: u16, down: i32, repeat: u16, vk: u16, scan: u16, char: u16, state: u32 };

extern fn GetStdHandle(which: u32) ?*anyopaque;
extern fn GetConsoleMode(h: *anyopaque, mode: *u32) i32;
extern fn SetConsoleMode(h: *anyopaque, mode: u32) i32;
extern fn GetConsoleScreenBufferInfo(h: *anyopaque, out: *ScreenInfo) i32;
extern fn ReadConsoleInputW(h: *anyopaque, out: *Record, n: u32, got: *u32) i32;
extern fn WaitForSingleObject(h: *anyopaque, ms: u32) u32;

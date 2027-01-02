// 终端的系统部分（Windows 的控制台）：打开虚拟终端输入，键就和别处一样是转义序列；读的是 ReadConsoleInputW（能等一会儿、知道窗口变大变小）
import .index.{Size};

/// 键从哪来、画面往哪去，和进来以前两头的模式。from、to 是另外打开的（标准输入、输出接着管道），空的是标准的那个
pub const Before = struct { input: u32, output: u32, from: ?*anyopaque = null, to: ?*anyopaque = null };

fn input_of(b: *const Before) ?*anyopaque { return b.from ?? GetStdHandle(0xfffffff6); } // STD_INPUT_HANDLE
fn output_of(b: *const Before) ?*anyopaque { return b.to ?? GetStdHandle(0xfffffff5); } // STD_OUTPUT_HANDLE

pub fn os_size() ?Size { return size_of(GetStdHandle(0xfffffff5) ?? return null); }
pub fn os_size_of(b: *const Before) ?Size { return size_of(output_of(b) ?? return null); }

fn size_of(h: *anyopaque) ?Size {
    var info: ScreenInfo = undefined;
    if (GetConsoleScreenBufferInfo(h, &info) == 0) return null;
    return .{ .columns = (info.right - info.left + 1) as u16, .rows = (info.bottom - info.top + 1) as u16 };
}

fn is_console(h: ?*anyopaque) bool {
    var mode: u32 = 0;
    return GetConsoleMode(h ?? return false, &mode) != 0;
}

// CONIN$、CONOUT$：这个进程的控制台，标准输入、输出接到哪都不管
fn console(name: []const u16) ?*anyopaque {
    const h = CreateFileW(name.ptr, 0xC0000000, 3, null, 3, 0, null); // GENERIC_READ | GENERIC_WRITE，共享读写，OPEN_EXISTING
    return if (#int_from_ptr(h) == ~(0 as usize)) null else h;
}

pub fn os_enter(mouse: bool, tty: bool) !Before {
    var b = Before{ .input = 0, .output = 0 };
    errdefer close_ends(&b);
    if (tty and !is_console(input_of(&b))) b.from = console(&conin);
    if (tty and !is_console(output_of(&b))) b.to = console(&conout);
    const input = input_of(&b) ?? return error.not_a_terminal;
    const output = output_of(&b) ?? return error.not_a_terminal;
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
    if (input_of(b)) |h| _ = SetConsoleMode(h, b.input);
    if (output_of(b)) |h| _ = SetConsoleMode(h, b.output);
    close_ends(b);
}

fn close_ends(b: *const Before) void {
    if (b.from) |h| _ = CloseHandle(h);
    if (b.to) |h| _ = CloseHandle(h);
}

/// 画面上的字写出去；走标准输出的不写，给 false
pub fn os_write(b: *const Before, s: []const u8) bool {
    const h = b.to ?? return false;
    var at: usize = 0;
    while (at < s.len) {
        var n: u32 = 0;
        if (WriteFile(h, s.ptr + at, #min(s.len - at, 0x8000) as u32, &n, null) == 0) break;
        at += n as usize;
    }
    return true;
}

const conin = [_]u16{ 'C', 'O', 'N', 'I', 'N', '$', 0 };
const conout = [_]u16{ 'C', 'O', 'N', 'O', 'U', 'T', '$', 0 };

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

// 没有字符的键。虚拟终端输入开着时，方向键来的是转义序列；没开的那会儿打进来的（两次提问之间先打好的）是虚拟键码，在这里换成
// 一样的序列（\x1b[A、\x1b[1;5D、\x1b[3~）。不认得的是空的
fn named_key(vk: u16, state: u32) .{ [8]u8, usize } {
    const mods: u8 = 1 + (if (state & 0x10 != 0) 1
        else 0) + (if (state & 0x3 != 0) 2 else 0) + (if (state & 0xc != 0) 4 else 0);
    const end: u8 = switch (vk) {
        0x26 => 'A',
        0x28 => 'B',
        0x27 => 'C',
        0x25 => 'D',
        0x24 => 'H',
        0x23 => 'F',
        else => '~'
    };
    const number: u8 = if (end != '~') '1'
        else switch (vk) { 0x2d => '2', 0x2e => '3', 0x21 => '5', 0x22 => '6', else => 0 };
    var b: [8]u8 = #zero([8]u8);
    if (number == 0) return .{ b, 0 };
    b[0] = 0x1b;
    b[1] = '[';
    if (mods == 1 and end != '~') { b[2] = end; return .{ b, 3 }; }
    b[2] = number;
    if (mods == 1) { b[3] = end; return .{ b, 4 }; }
    b[3] = ';';
    b[4] = '0' + mods;
    b[5] = end;
    return .{ b, 6 };
}

// 读到的字（UTF-8）放进 buf，等 ms 毫秒（null 一直等）；到时间、窗口变了是 0。一次最多等四分之一秒，同 Linux 的那份：
// 伪终端里“窗口变了”的通知可能比新的大小先到，那时查到的还是旧的，一直等下去就再也不知道变过
pub fn os_read(b: *const Before, buf: []u8, ms: ?u32) !usize {
    const h = input_of(b) ?? return error.end_of_stream;
    if (buf.len < 8) return 0;
    if (WaitForSingleObject(h, #min(ms ?? 250, 250)) != 0) return 0;
    var got: [32]Record = undefined;
    var n: u32 = 0;
    // 一个记录最多出六个字节（方向键带着 Ctrl 的）
    if (ReadConsoleInputW(h, &got[0], #min(got.len, buf.len / 8) as u32, &n) == 0) return error.end_of_stream;
    var len: usize = 0;
    for *r in got[0 .. n as usize] {
        if (r.kind != 1 or r.down == 0 and r.vk != 0x12) continue; // KEY_EVENT；松开的不算（按着 Alt 敲数字的在松开 Alt 时给字）
        var c = r.char;
        if (c == 0) {
            if (r.down == 0) continue;
            if (r.vk == 0x20) { buf[len] = 0; len += 1; continue; } // Ctrl+空格
            const seq = named_key(r.vk, r.state);
            if (len + seq.1 > buf.len) return len;
            mem.copy(buf[len..], seq.0[0..seq.1]);
            len += seq.1;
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
extern fn CreateFileW(
    name: [*]const u16, access: u32, share: u32, security: ?*anyopaque, how: u32, flags: u32, like: ?*anyopaque
) ?*anyopaque;
extern fn CloseHandle(h: ?*anyopaque) i32;
extern fn WriteFile(h: ?*anyopaque, data: [*]const u8, n: u32, wrote: ?*u32, ov: ?*anyopaque) i32;
extern fn GetConsoleMode(h: *anyopaque, mode: *u32) i32;
extern fn SetConsoleMode(h: *anyopaque, mode: u32) i32;
extern fn GetConsoleScreenBufferInfo(h: *anyopaque, out: *ScreenInfo) i32;
extern fn ReadConsoleInputW(h: *anyopaque, out: *Record, n: u32, got: *u32) i32;
extern fn WaitForSingleObject(h: *anyopaque, ms: u32) u32;

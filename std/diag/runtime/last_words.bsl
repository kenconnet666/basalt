//*
没有地方打字的窗口程序（双击起来的，package.jsonc 的 "app": { "window": true }）panic、崩溃、main 交出了错误：
本来一声不响就没了，现在把整份报告存进临时文件夹的 <程序名>-crash.txt，弹一个框说是什么、存在哪。
只在 Windows、标准错误没有地方去的时候；有终端、有管道的照旧只打字。BASALT_CRASH_BOX=0 只存不弹。

这里什么都可能已经坏了：不要内存、不拿锁，弹框另起一个线程——在出事的线程上弹会跑它的消息循环，又回到出了错的界面里去。
*//
import builtin;

const on = builtin.os == .windows;
const most: usize = 16 * 1024;

var kept: [most]u8 = undefined; // 报告：满了后面的不要
var kept_len: usize = 0;
var listening: bool = false;

/// 报告开始了（panic、崩溃的头一行以前，main 的错误打出来以前）
pub fn listen() void { if (on) start(); }

fn start() void {
    if (listening or has_place()) return;
    kept_len = 0;
    listening = true;
}

/// 打不出去的那一段
pub fn hear(ptr: [*]const u8, len: usize) void {
    if (!listening) return;
    for i in [0..#min(len, most - kept_len)) {
        kept[kept_len] = ptr[i];
        kept_len += 1;
    }
}

fn has_place() bool {
    const h = GetStdHandle(0xfffffff4) ?? return false; // STD_ERROR_HANDLE
    return #int_from_ptr(h) != ~(0 as usize) and GetFileType(h) != 0;
}

var file: [600]u16 = undefined; // 存在哪；0 结尾

/// 报告打完了，进程要结束了：存下来、弹框，等人按了再回来
pub fn speak() void { if (on) tell(); }

fn tell() void {
    if (!listening or kept_len == 0) return;
    listening = false;
    var saved = save();
    var off: [4]u16 = undefined;
    if (GetEnvironmentVariableW(&wide("BASALT_CRASH_BOX"), &off, 4) == 1 and off[0] == '0') return;
    const thread = CreateThread(null, 1 << 18, show, &saved, 0, null) ?? return;
    _ = WaitForSingleObject(thread, 0xffffffff);
}

pub fn wide(comptime s: []const u8) [s.len + 1]u16 {
    var out: [s.len + 1]u16 = undefined;
    for c, i in s, [0..) { out[i] = c; }
    out[s.len] = 0;
    return out;
}

// 临时文件夹\<程序名>-crash.txt；存不下来给 false
fn save() bool {
    var short: [301]u16 = undefined;
    const some = GetTempPathW(300, &short);
    if (some == 0 or some > 300) return false;
    var n = GetLongPathNameW(&short, &file, 300) as usize; // C:\Users\LIONHE~1 这样的写全
    if (n == 0 or n > 300) return false;
    n = own_name(n);
    for c in "-crash.txt\0" { file[n] = c; n += 1; }
    const h = CreateFileW(&file, 0x40000000, 1, null, 2, 0x80, null) ?? return false; // GENERIC_WRITE、读得到、总是新建
    if (#int_from_ptr(h) == ~(0 as usize)) return false;
    var done: u32 = 0;
    const ok = WriteFile(h, &kept, kept_len as u32, &done, null) != 0;
    _ = CloseHandle(h);
    return ok;
}

// 程序自己的文件名（不带文件夹、不带 .exe）写到 file 的 at 起，给结尾在哪
fn own_name(at: usize) usize {
    var path: [1024]u16 = undefined;
    const len = GetModuleFileNameW(null, &path, 1024) as usize;
    var from = len;
    while (from > 0 and path[from - 1] != '\\') from -= 1;
    var to = len;
    if (to > from + 4 and path[to - 4] == '.') to -= 4;
    var n = at;
    for i in [from..#min(to, from + 200)) { file[n] = path[i]; n += 1; }
    return n;
}

// 框里的字：栈以前的那几行（出了什么事、在哪一行），再说整份在哪
fn show(saved: *bool) u32 {
    const mark = "\nstack trace:";
    var end = kept_len;
    for i in [0..kept_len) {
        if (i + mark.len > kept_len) break;
        var same = true;
        for c, k in mark, [0..) { if (kept[i + k] != c) { same = false; break; } }
        if (same) { end = i; break; }
    }
    var text: [3000]u16 = undefined;
    var n = MultiByteToWideChar(65001, 0, &kept, #min(end, 1800) as i32, &text, 2000) as usize;
    if (saved.*) {
        for c in "\n\nThe whole report is in\n" { text[n] = c; n += 1; }
        var i: usize = 0;
        while (file[i] != 0 and n < text.len - 1) : (i += 1) { text[n] = file[i]; n += 1; }
    }
    text[n] = 0;
    const user = LoadLibraryW(&wide("user32.dll")) ?? return 0;
    const call = GetProcAddress(user, "MessageBoxW") ?? return 0;
    const box = call as *fn (?*anyopaque, [*:0]const u16, [*:0]const u16, u32) i32;
    var title: [204]u16 = undefined;
    title_of(&title);
    _ = box(null, (&text) as [*:0]const u16, (&title) as [*:0]const u16, 0x10 | 0x10000 | 0x40000); // 错误的图标、到前面来、在最上面
    return 0;
}

// <程序名>
fn title_of(out: *[204]u16) void {
    var from: usize = 0;
    for i in [0..file.len) { if (file[i] == 0) break; if (file[i] == '\\') from = i + 1; }
    var n: usize = 0;
    while (n < 200 and file[from + n] != 0) : (n += 1) out[n] = file[from + n];
    if (n > 10) n -= 10; // -crash.txt
    out[n] = 0;
}

extern fn GetStdHandle(which: u32) ?*anyopaque;
extern fn GetFileType(h: *anyopaque) u32;
extern fn GetEnvironmentVariableW(name: [*]const u16, out: [*]u16, size: u32) u32;
extern fn GetTempPathW(size: u32, out: [*]u16) u32;
extern fn GetLongPathNameW(from: [*]const u16, to: [*]u16, size: u32) u32;
extern fn GetModuleFileNameW(module: ?*anyopaque, out: [*]u16, size: u32) u32;
extern fn CreateFileW(
    name: [*]const u16, access: u32, share: u32, sec: ?*anyopaque, how: u32, flags: u32, t: ?*anyopaque
) ?*anyopaque;
extern fn WriteFile(h: *anyopaque, data: [*]const u8, size: u32, done: *u32, o: ?*anyopaque) i32;
extern fn CloseHandle(h: *anyopaque) i32;
extern fn MultiByteToWideChar(page: u32, flags: u32, from: [*]const u8, size: i32, to: [*]u16, most: i32) i32;
extern fn CreateThread(
    sec: ?*anyopaque, stack: usize, f: *fn (*bool) u32, arg: *bool, flags: u32, id: ?*u32
) ?*anyopaque;
extern fn WaitForSingleObject(h: *anyopaque, ms: u32) u32;
extern fn LoadLibraryW(name: [*]const u16) ?*anyopaque;
extern fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) ?*anyopaque;

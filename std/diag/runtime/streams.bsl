// 宿主标准输出和测试捕获。不经过标准库的分配器、锁、格式化或错误处理。
// Windows 自己写标准句柄（WriteFile；toolchain.md 第 3 节的 ④：不链 C 库），接到文件、管道上时攒着写（底下的 Held）；
// 别的系统照旧用 C 库的 FILE，和 C 的缓冲、正常退出时的刷新共用。
import builtin;
import .last_words;

extern var stdout: *anyopaque;
extern var stderr: *anyopaque;
extern var __stdoutp: *anyopaque;
extern var __stderrp: *anyopaque;
extern fn fwrite(p: [*]const u8, size: usize, count: usize, file: *anyopaque) usize;
extern fn fflush(file: ?*anyopaque) i32;
extern fn bs_sys_alloc(size: usize, align: usize) ?[*]u8;
extern fn bs_sys_free(p: ?[*]u8, size: usize, align: usize) void;
extern fn GetStdHandle(which: u32) ?*anyopaque;
extern fn WriteFile(h: *anyopaque, p: [*]const u8, n: u32, written: *u32, overlapped: ?*anyopaque) i32;

const windows = builtin.os == .windows;

// C 库的 FILE（Windows 不用）
fn stream(fd: u32) *anyopaque {
    if (builtin.os == .macos) {
        return if (fd == 1) __stdoutp else __stderrp;
    } else {
        return if (fd == 1) stdout else stderr;
    }
}

// 每个线程一次捕获。end 把缓冲的所有权交给运行器，下一次写入不能覆盖已经交出的内容。
const Capture = struct {
    active: bool = false,
    data: ?[*]u8 = null,
    len: usize = 0,
    capacity: usize = 0,

    fn append(self: *Capture, p: [*]const u8, n: usize) void {
        if (n == 0) return;
        const need = #checked_add(self.len, n) ?? return;
        const max = ~(0 as usize) >> 1;
        if (need > max) return;
        if (need > self.capacity) {
            // 要不到内存就保留已经收下的内容。不能在 panic 或测试输出路径上再报错。
            const cap = #max(need, #max(4096, #min(max, self.capacity * 2)));
            self.data = resize(self.data, self.len, cap) ?? return;
            self.capacity = cap;
        }
        const dst = self.data.! + self.len;
        for i in [0..n) { dst[i] = p[i]; }
        self.len = need;
    }
};

threadlocal var capture: Capture = .{};

export fn bs_capture_begin() void {
    capture.active = true;
    capture.len = 0;
}

// 交出的缓冲照 bs_capture_free 的约定放：前一个字里记着整块的容量（放的时候要大小）
export fn bs_capture_end(len: *usize) ?[*]u8 {
    const data = capture.data;
    len.* = capture.len;
    capture = .{};
    return data;
}

export fn bs_capture_free(p: ?[*]u8) void {
    release(p);
}

// 运行时自己的变长缓冲（捕获的输出、测试分配器的账）：经系统分配，前面多留一个字记容量，放的时候不用调用方记着大小
const header = 2 * #size_of(usize); // 保持 16 对齐

// 换一块能放 want 字节的，前 used 字节拷过去、旧的放掉；要不到是 null（旧的不动）
pub fn resize(old: ?[*]u8, used: usize, want: usize) ?[*]u8 {
    const block = bs_sys_alloc(want + header, header) ?? return null;
    #ptr_from_int(*usize, #int_from_ptr(block)).* = want;
    const fresh = block + header;
    if (old) |o| {
        for i in [0..used) { fresh[i] = o[i]; }
        release(o);
    }
    return fresh;
}

pub fn release(p: ?[*]u8) void {
    const q = p ?? return;
    const block = q - header;
    bs_sys_free(block, #ptr_from_int(*const usize, #int_from_ptr(block)).* + header, header);
}

const Sink = *fn (?*anyopaque, i32, [*]const u8, usize) void;
const Destination = struct { entry: usize = 0, context: usize = 0 };

// 回调和上下文必须属于同一次安装。写者只改备用槽，最后一次发布；读者不拿锁，
// 即使崩溃报告打断了正在切换的线程，也能看到上一份完整的输出口。调用回调时不占锁。
var slots: [2]Destination = .{ .{}, .{} };
var generation: u32 = 0;
var publishing: u32 = 0;

export fn bs_set_output_sink(sink: ?Sink, ctx: ?*anyopaque) void {
    if (!windows) _ = fflush(stream(1));
    while (#atomic_cmpxchg(&publishing, 0, 1, .acquire, .relaxed) != null) {}
    const next = #atomic_load(&generation, .seq_cst) +% 1;
    const slot = &slots[next & 1];
    #atomic_store(&slot.context, if (ctx != null) #int_from_ptr(ctx) else 0, .seq_cst);
    #atomic_store(&slot.entry, if (sink != null) #int_from_ptr(sink) else 0, .seq_cst);
    #atomic_store(&generation, next, .seq_cst);
    #atomic_store(&publishing, 0, .release);
}

fn destination() Destination {
    while (true) {
        const seen = #atomic_load(&generation, .seq_cst);
        const slot = &slots[seen & 1];
        const entry = #atomic_load(&slot.entry, .seq_cst);
        const context = #atomic_load(&slot.context, .seq_cst);
        if (seen == #atomic_load(&generation, .seq_cst)) return .{ .entry, .context };
    }
}

export fn bs_output_redirected() bool {
    return capture.active or destination().entry != 0;
}

fn write(fd: u32, ptr: [*]const u8, len: usize) void {
    if (capture.active) {
        capture.append(ptr, len);
        return;
    }
    send(fd, ptr, len);
}

fn send(fd: u32, ptr: [*]const u8, len: usize) void {
    // 坏地址在拿锁以前就露出来：崩在锁里头，前面攒着的没人写得出去
    if (len != 0) _ = (ptr as *const volatile u8).* +% ((ptr + (len - 1)) as *const volatile u8).*;
    const dest = destination();
    if (dest.entry != 0) {
        const sink = #ptr_from_int(Sink, dest.entry);
        const ctx: ?*anyopaque = if (dest.context == 0) null else #ptr_from_int(*anyopaque, dest.context);
        sink(ctx, fd as i32, ptr, len);
        return;
    }
    if (windows) {
        if (fd == 1) return hold(ptr, len);
        flush_held(false);
        write_handle(fd, ptr, len);
        return;
    }
    if (fd == 2) _ = fflush(stream(1));
    if (fwrite(ptr, 1, len, stream(fd)) != len) gone(fd);
}

// 标准输出的那一头关了（程序 | head）时叫它：安静地结束，不接着算一堆没人要的东西。crash.bsl 在进程开头填上；
// 编成库给别人用的没有它，不结束人家的进程
pub var when_closed: ?*fn () void = null;

fn gone(fd: u32) void {
    if (fd != 1) return;
    // 不写 x in .{ … }：它要标准库的模块，这里在最底下
    const code: u32 = if (windows) GetLastError()
        else if (builtin.os == .linux or builtin.os == .android or builtin.os == .macos) errno() as u32
        else 0;
    const closed = if (windows) code == 109 or code == 232 else code == 32; // BROKEN_PIPE、NO_DATA；EPIPE
    if (closed) if (when_closed) |f| f();
}

extern fn GetLastError() u32;

fn errno() i32 {
    if (builtin.os == .macos) return __error().*;
    if (builtin.os == .android) return __errno().*;
    return __errno_location().*;
}

extern fn __errno_location() *i32;
extern fn __error() *i32;
extern fn __errno() *i32;

// ---------------------------------------------------------------- Windows：接到文件、管道上时攒着写
// 一行一次 WriteFile 要几微秒到二十微秒：一百万行 19.8 秒，攒着写 0.1 秒（2027-01-02 量的）。攒下的最多留一会儿：攒下头一个字节时
// 叫醒一个线程，它歇 10 毫秒替我们写出去——接到管道上的服务器、慢慢算的程序，日志照样马上看得见。写标准错误、起子进程、退出以前
// 先写出去，先后不乱。接在终端上的、在调试器里跑的、编成库给别人用的（它不知道人家什么时候退）不攒
const Held = struct {
    lock: usize = 0, // SRWLOCK
    how: u32 = 0, // 0 还没看、1 直接写、2 攒着
    len: usize = 0,
    bell: ?*anyopaque = null, // 攒下头一个字节时响
    bytes: [16384]u8 = #zero([16384]u8),
};

var held: Held = .{};

fn hold(ptr: [*]const u8, len: usize) void {
    if (#atomic_load(&held.how, .acquire) == 1) return write_handle(1, ptr, len);
    if (len == 0) return;
    AcquireSRWLockExclusive(&held.lock);
    if (held.how == 0) #atomic_store(&held.how, how_to_hold(), .release);
    var ok = true;
    if (held.how == 1 or len > held.bytes.len - held.len) ok = put_held();
    if (held.how == 1 or len >= held.bytes.len) ok = ok and put(1, ptr, len)
    else {
        if (held.len == 0) _ = SetEvent(held.bell);
        for i in [0..len) { held.bytes[held.len + i] = ptr[i]; }
        held.len += len;
    }
    ReleaseSRWLockExclusive(&held.lock);
    if (!ok) gone(1); // 放了锁再说：它要结束进程
}

fn how_to_hold() u32 {
    if (when_closed == null or IsDebuggerPresent() != 0) return 1;
    const kind = GetFileType(GetStdHandle(0xfffffff5) ?? return 1);
    if (kind != 1 and kind != 3) return 1; // FILE_TYPE_DISK、FILE_TYPE_PIPE
    held.bell = CreateEventW(null, 0, 0, null) ?? return 1;
    const t = CreateThread(null, 0x10000, put_soon, null, 0x10000, null) ?? return 1; // STACK_SIZE_PARAM_IS_A_RESERVATION
    _ = CloseHandle(t);
    return if (atexit(put_last) == 0) 2 else 1;
}

fn put_soon(nothing: ?*anyopaque) u32 {
    _ = nothing;
    while (true) {
        _ = WaitForSingleObject(held.bell, 0xffffffff);
        Sleep(10);
        flush_held(true);
    }
}

fn put_last() void { flush_held(false); }

// patient 是一直等到拿着锁；不是的最多等十分之一秒——要报崩溃、要退出了，拿着锁的也许就是出事的那个线程
fn flush_held(patient: bool) void {
    if (#atomic_load(&held.how, .acquire) != 2) return;
    if (patient) AcquireSRWLockExclusive(&held.lock) else {
        var tries: u32 = 0;
        while (TryAcquireSRWLockExclusive(&held.lock) == 0) : (tries += 1) { if (tries == 100) return; Sleep(1); }
    }
    const ok = put_held();
    ReleaseSRWLockExclusive(&held.lock);
    if (!ok) gone(1);
}

// 拿着锁叫
fn put_held() bool {
    const n = held.len;
    held.len = 0;
    return n == 0 or put(1, &held.bytes, n);
}

extern fn AcquireSRWLockExclusive(lock: *usize) void;
extern fn TryAcquireSRWLockExclusive(lock: *usize) u8;
extern fn ReleaseSRWLockExclusive(lock: *usize) void;
extern fn IsDebuggerPresent() i32;
extern fn GetFileType(h: *anyopaque) u32;
extern fn CreateEventW(attributes: ?*anyopaque, manual: i32, set: i32, name: ?*anyopaque) ?*anyopaque;
extern fn SetEvent(h: ?*anyopaque) i32;
extern fn WaitForSingleObject(h: ?*anyopaque, ms: u32) u32;
extern fn CreateThread(
    attributes: ?*anyopaque, stack: usize, start: *fn (?*anyopaque) u32, with: ?*anyopaque, flags: u32, id: ?*u32
) ?*anyopaque;
extern fn CloseHandle(h: *anyopaque) i32;
extern fn Sleep(ms: u32) void;
extern fn atexit(f: *fn () void) i32;

// 写满为止（管道、文件、控制台都是字节；控制台的代码页启动时设成 UTF-8）。写不进去（句柄关了）就丢掉
fn write_handle(fd: u32, ptr: [*]const u8, len: usize) void {
    if (fd == 2) last_words.hear(ptr, len); // 没有地方打字的窗口程序
    if (!put(fd, ptr, len)) gone(fd);
}

fn put(fd: u32, ptr: [*]const u8, len: usize) bool {
    const h = GetStdHandle(if (fd == 2) 0xfffffff4 else 0xfffffff5) ?? return true; // STD_ERROR_HANDLE、STD_OUTPUT_HANDLE
    var at: usize = 0;
    while (at < len) {
        var done: u32 = 0;
        if (WriteFile(h, ptr + at, #min(len - at, 0x40000000) as u32, &done, null) == 0 or done == 0) return false;
        at += done;
    }
    return true;
}

pub const write_stdout = bs_write_stdout;
pub const write_stderr = bs_write_stderr;
pub const flush_stdout = bs_flush_stdout;
pub const flush_stderr = bs_flush_stderr;

export fn bs_write_stdout(ptr: [*]const u8, len: usize) void {
    write(1, ptr, len);
}

export fn bs_write_stderr(ptr: [*]const u8, len: usize) void {
    write(2, ptr, len);
}

export fn bs_flush_stdout() void {
    if (bs_output_redirected()) return;
    if (windows) flush_held(true) else if (fflush(stream(1)) != 0) gone(1);
}

/// 同 flush_stdout，不死等：出事的也许就是拿着锁的那个线程（打报告以前）
pub fn flush_soon() void {
    if (windows) flush_held(false) else bs_flush_stdout();
}

export fn bs_flush_stderr() void {
    if (!windows and !bs_output_redirected()) _ = fflush(stream(2));
}

// 标准输出不缓冲（消毒器的构建、热重载的开发档：中止前、改代码前写的都马上出去）
pub fn unbuffer_stdout() void {
    if (windows) #atomic_store(&held.how, 1, .release) else _ = setvbuf(stream(1), null, 2, 0); // _IONBF
}

extern fn setvbuf(file: *anyopaque, buf: ?[*]u8, mode: i32, size: usize) i32;

// 退出前写出 C 所有的流（C 库写的也在里面）；Windows 上只有 basalt 自己攒的，包里的 C 代码的 FILE 由它自己的 C 库管
pub fn flush_all() void {
    if (windows) flush_held(false) else _ = fflush(null);
}

// 这个线程攒着的直接写出去、不再攒（要结束进程了：崩溃、测试外的 panic）。不走输出口的回调，不放缓冲（崩溃时不碰堆）
export fn bs_capture_dump() void {
    dump_capture();
}

pub fn dump_capture() void {
    if (!capture.active) return;
    var len: usize = 0;
    const bytes = bs_capture_end(&len) ?? return;
    if (windows) {
        flush_held(false);
        write_handle(1, bytes, len);
        return;
    }
    const out = stream(1);
    _ = fflush(out);
    if (len != 0) _ = fwrite(bytes, 1, len, out);
    _ = fflush(out);
}

// 宿主标准输出和测试捕获。不经过标准库的分配器、锁、格式化或错误处理。
// Windows 直接写标准句柄（WriteFile，不缓冲；toolchain.md 第 3 节的 ④：不链 C 库）；别的系统照旧用 C 库的 FILE，
// 和 C 的缓冲、正常退出时的刷新共用。
import builtin;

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
    flush_line();
    line.depth = 0; // 上一个测试在打一行的中间 panic 了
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

// io.print / println 一次要写的几段先攒着，一次写出去：Windows 上我们不缓冲，一段一次 WriteFile 的话，几个进程写同一个文件、管道时
// 会穿插（12-23 全测的汇总行拼成过“4 passed, 01 failed”），也慢。只管标准输出：panic 的话写标准错误，写之前先把攒着的送走
const Line = struct { depth: u32 = 0, len: usize = 0, buf: [1024]u8 = undefined };

threadlocal var line: Line = .{};

export fn bs_line_begin() void {
    if (windows) line.depth += 1;
}

export fn bs_line_end() void {
    if (!windows) return;
    line.depth -= 1;
    if (line.depth == 0) flush_line();
}

fn flush_line() void {
    const n = line.len;
    if (n == 0) return;
    line.len = 0;
    send(1, &line.buf, n);
}

fn write(fd: u32, ptr: [*]const u8, len: usize) void {
    if (capture.active) {
        capture.append(ptr, len);
        return;
    }
    if (windows) {
        if (fd != 1 or line.len + len > line.buf.len) flush_line();
        if (fd == 1 and line.depth != 0 and len <= line.buf.len) {
            for i in [0..len) { line.buf[line.len + i] = ptr[i]; }
            line.len += len;
            return;
        }
    }
    send(fd, ptr, len);
}

fn send(fd: u32, ptr: [*]const u8, len: usize) void {
    const dest = destination();
    if (dest.entry != 0) {
        const sink = #ptr_from_int(Sink, dest.entry);
        const ctx: ?*anyopaque = if (dest.context == 0) null else #ptr_from_int(*anyopaque, dest.context);
        sink(ctx, fd as i32, ptr, len);
        return;
    }
    if (windows) {
        write_handle(fd, ptr, len);
        return;
    }
    if (fd == 2) _ = fflush(stream(1));
    _ = fwrite(ptr, 1, len, stream(fd));
}

// 写满为止（管道、文件、控制台都是字节；控制台的代码页启动时设成 UTF-8）。写不进去（句柄关了）就丢掉
fn write_handle(fd: u32, ptr: [*]const u8, len: usize) void {
    const h = GetStdHandle(if (fd == 2) 0xfffffff4 else 0xfffffff5) ?? return; // STD_ERROR_HANDLE、STD_OUTPUT_HANDLE
    var at: usize = 0;
    while (at < len) {
        var done: u32 = 0;
        if (WriteFile(h, ptr + at, #min(len - at, 0x40000000) as u32, &done, null) == 0 or done == 0) return;
        at += done;
    }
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
    flush_line();
    if (!windows and !bs_output_redirected()) _ = fflush(stream(1));
}

export fn bs_flush_stderr() void {
    if (!windows and !bs_output_redirected()) _ = fflush(stream(2));
}

// 标准输出不缓冲（消毒器的构建、热重载的开发档：中止前、改代码前写的都马上出去）
pub fn unbuffer_stdout() void {
    if (!windows) _ = setvbuf(stream(1), null, 2, 0); // _IONBF；Windows 本来就不缓冲
}

extern fn setvbuf(file: *anyopaque, buf: ?[*]u8, mode: i32, size: usize) i32;

// 退出前写出 C 所有的流（C 库写的也在里面）；Windows 上 basalt 自己不缓冲，包里的 C 代码的 FILE 由它自己的 C 库管
pub fn flush_all() void {
    flush_line();
    if (!windows) _ = fflush(null);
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
        write_handle(1, bytes, len);
        return;
    }
    const out = stream(1);
    _ = fflush(out);
    if (len != 0) _ = fwrite(bytes, 1, len, out);
    _ = fflush(out);
}

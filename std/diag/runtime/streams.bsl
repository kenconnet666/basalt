// 宿主标准输出和测试捕获。这里只依赖 libc，不经过标准库的分配器、锁、格式化或错误处理。
// 平台的 FILE 由 C 库持有，继续与 C 的缓冲、换行模式、正常退出时的刷新共用。
import builtin;

extern var stdout: *anyopaque;
extern var stderr: *anyopaque;
extern var __stdoutp: *anyopaque;
extern var __stderrp: *anyopaque;
extern fn __acrt_iob_func(index: u32) *anyopaque;
extern fn fwrite(p: [*]const u8, size: usize, count: usize, file: *anyopaque) usize;
extern fn fflush(file: ?*anyopaque) i32;
extern fn realloc(p: ?[*]u8, size: usize) ?[*]u8;
extern fn free(p: ?[*]u8) void;
extern fn memcpy(dst: [*]u8, src: [*]const u8, size: usize) [*]u8;

pub fn stream(fd: u32) *anyopaque {
    if (builtin.os == .windows) {
        return __acrt_iob_func(fd);
    } else if (builtin.os == .macos) {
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
            self.data = realloc(self.data, cap) ?? return;
            self.capacity = cap;
        }
        _ = memcpy(self.data.! + self.len, p, n);
        self.len = need;
    }
};

threadlocal var capture: Capture = .{};

export fn bs_capture_begin() void {
    capture.active = true;
    capture.len = 0;
}

export fn bs_capture_end(len: *usize) ?[*]u8 {
    const data = capture.data;
    len.* = capture.len;
    capture = .{};
    return data;
}

export fn bs_capture_free(p: ?[*]u8) void {
    free(p);
}

const Sink = *fn (?*anyopaque, i32, [*]const u8, usize) void;
const Destination = struct { entry: usize = 0, context: usize = 0 };

// 回调和上下文必须属于同一次安装。写者只改备用槽，最后一次发布；读者不拿锁，
// 即使崩溃报告打断了正在切换的线程，也能看到上一份完整的输出口。调用回调时不占锁。
var slots: [2]Destination = .{ .{}, .{} };
var generation: u32 = 0;
var publishing: u32 = 0;

export fn bs_set_output_sink(sink: ?Sink, ctx: ?*anyopaque) void {
    _ = fflush(stream(1));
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
    const dest = destination();
    if (dest.entry != 0) {
        const sink = #ptr_from_int(Sink, dest.entry);
        const ctx: ?*anyopaque = if (dest.context == 0) null else #ptr_from_int(*anyopaque, dest.context);
        sink(ctx, fd as i32, ptr, len);
        return;
    }
    if (fd == 2) _ = fflush(stream(1));
    _ = fwrite(ptr, 1, len, stream(fd));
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
    if (!bs_output_redirected()) _ = fflush(stream(1));
}

export fn bs_flush_stderr() void {
    if (!bs_output_redirected()) _ = fflush(stream(2));
}

// 标准输出不缓冲（消毒器的构建、热重载的开发档：中止前、改代码前写的都马上出去）
pub fn unbuffer_stdout() void {
    _ = setvbuf(stream(1), null, if (builtin.os == .windows) 4 else 2, 0); // _IONBF
}

extern fn setvbuf(file: *anyopaque, buf: ?[*]u8, mode: i32, size: usize) i32;

// 退出前写出 C 所有的流（C 库写的也在里面）
pub fn flush_all() void {
    _ = fflush(null);
}

// 这个线程攒着的直接写出去、不再攒（要结束进程了：崩溃、测试外的 panic）。不走输出口的回调，不放缓冲（崩溃时不碰堆）
export fn bs_capture_dump() void {
    dump_capture();
}

pub fn dump_capture() void {
    if (!capture.active) return;
    var len: usize = 0;
    const bytes = bs_capture_end(&len) ?? return;
    const out = stream(1);
    _ = fflush(out);
    if (len != 0) _ = fwrite(bytes, 1, len, out);
    _ = fflush(out);
}

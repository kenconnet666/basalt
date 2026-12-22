// 线程的系统原语（thread.bsl 用）：Linux、macOS、安卓的 pthread（Windows 的在 thread_os.windows.bsl）

import std.core.mem;
import std.sys.posix;

// 起一个线程跑 B.posix_entry(b)；stack 是栈的大小（只是保留的地址，碰到的页才占内存）。返回 pthread_t，起不了是 null
pub fn os_spawn(B: type, b: *B, stack: usize) ?usize {
    const entry: *fn (?*anyopaque) ?*anyopaque = B.posix_entry;
    var attr: PthreadAttr = undefined;
    if (pthread_attr_init(&attr) != 0) return null;
    _ = pthread_attr_setstacksize(&attr, stack);
    var t: usize = 0;
    const status = pthread_create(&t, &attr, entry, b);
    _ = pthread_attr_destroy(&attr);
    return if (status == 0) t else null;
}

pub fn os_join(handle: usize) void {
    _ = pthread_join(handle, null);
}

pub fn os_detach(handle: usize) void {
    _ = pthread_detach(handle);
}

// 被信号打断时接着睡剩下的（和阻塞文件 IO 共用系统实现）
pub fn os_sleep_ns(ns: u64) void {
    posix.sleep_ns(ns);
}

pub fn os_cpu_count() usize {
    const n = sysconf(posix.sc_nprocessors_onln);
    return if (n > 0) n as usize else 1;
}

// 系统调用号按架构、macOS 另外问（std/sys/posix.bsl）
pub fn os_thread_id() u64 {
    return posix.thread_id();
}

// 只留前 15 个字节（Linux 的上限）；macOS 的 pthread_setname_np 只收名字、只改自己这个线程
pub fn os_set_name(name: []const u8) void {
    var buf: [16]u8 = undefined;
    const n = #min(name.len, 15);
    mem.copy(buf[0..n], name[0..n]);
    buf[n] = 0;
    if (posix.darwin) {
        _ = darwin_setname(&buf);
    } else {
        _ = pthread_setname_np(pthread_self(), &buf);
    }
}

const PthreadAttr = struct { _opaque: [8]u64 }; // pthread_attr_t：56 字节、8 字节对齐（macOS 的 64 字节也放得下）
// pthread_t 是 unsigned long（32 位的系统上 4 字节；macOS 上是指针）
extern fn pthread_create(
    t: *usize, attr: ?*const PthreadAttr, start: *fn (?*anyopaque) ?*anyopaque, arg: ?*anyopaque
) i32;
extern fn pthread_join(t: usize, ret: ?*?*anyopaque) i32;
extern fn pthread_detach(t: usize) i32;
extern fn pthread_self() usize;
extern fn pthread_setname_np(t: usize, name: [*:0]const u8) i32;
@link_name("pthread_setname_np") extern fn darwin_setname(name: [*:0]const u8) i32;
extern fn pthread_attr_init(attr: *PthreadAttr) i32;
extern fn pthread_attr_destroy(attr: *PthreadAttr) i32;
extern fn pthread_attr_setstacksize(attr: *PthreadAttr, size: usize) i32;
extern fn sysconf(name: i32) isize; // long（32 位上 4 字节：写成 i64 时高半是垃圾）

// std.io 的几份 Windows 实现共用、只有 Windows 有的（build.md 第 1 节：只属于一个平台的放进只有那一份的模块，不混进几份共同的接口）

import std.core.collections.{HashMap};
import std.heap;
import std.thread.sync;
import .fs.{File};
import .process.{Child};

// 子进程已经结束了：拿退出码（句柄还开着，process.Child 说了才关）
pub fn collect_windows(c: *const Child) u32 {
    var code: u32 = 255;
    _ = GetExitCodeProcess(#ptr_from_int(*anyopaque, c.handle as usize), &code);
    if (c.job != -1) tie_job(c.job, false); // 它自己结束的：它留下的后台进程不算
    return code;
}

/// on：作业的句柄一关（这个进程没了，被强行结束的也算），里面的进程都结束；自己要脱开的后台进程（spawn_detached）脱得开
pub fn tie_job(job: i64, on: bool) void {
    var x: JobLimits = .{ .flags = if (on) 0x2000 | 0x800 else 0 }; // KILL_ON_JOB_CLOSE | BREAKAWAY_OK
    _ = SetInformationJobObject(#ptr_from_int(*anyopaque, job as usize), 9, &x, #size_of(JobLimits) as u32);
}

/// 接在事件循环的完成端口上的句柄：文件、管道、套接字。整个进程一张表：阻塞的 Io、别的循环也会拿着它们读写、把它们关掉（2027-01-02
/// 以前每个循环记自己的。文件拿到别处用，普通的 ReadFile 要么失败，要么做完了往人家的端口投一个不认识的通知，循环就崩；套接字在别处
/// 关了、号给了新开的，循环以为早就接好了，在它上面等就永远等下去）
pub const Place = struct {
    port: usize, // 做完了往哪个完成端口投
    pos: u64 = 0, // 文件是 overlapped 的，没有自己的位置：顺序读写到哪了
    append: bool = false,
    v6: bool = false, // 套接字的
    guest: bool = false, // 套接字：别处建的、第一次用时接上的（evented_os.windows.bsl 的 ours）
    born: u32 = 0, // 第几个：句柄关掉以后号马上可能给新开的，等在旧的上面的照它认
};

var places: HashMap(i64, Place) = .{};
var places_lock: sync.Mutex = .{};
var places_count: u32 = 0; // 一个也没有的时候不用拿锁
var places_born: u32 = 0;

/// 记上，给它是第几个
pub fn place_put(h: i64, p: Place) u32 {
    var g = places_lock.lock();
    defer g.deinit();
    places_born +%= 1;
    places.put(heap.gpa(), h, .{ ..p, .born = places_born });
    #atomic_store(&places_count, places.len() as u32, .release);
    return places_born;
}

pub fn place_of(h: i64) ?Place {
    if (#atomic_load(&places_count, .acquire) == 0) return null;
    var g = places_lock.lock();
    defer g.deinit();
    return places.get(h);
}

/// 在第 born 个上读写了 n 个字节
pub fn place_moved(h: i64, born: u32, n: usize) void {
    var g = places_lock.lock();
    defer g.deinit();
    if (places.get_ptr(h)) |p| { if (p.born == born) p.pos += n; }
}

/// 句柄要关了（先叫它、再关）
pub fn place_gone(h: i64) void {
    if (#atomic_load(&places_count, .acquire) == 0) return;
    var g = places_lock.lock();
    defer g.deinit();
    _ = places.remove(h);
    #atomic_store(&places_count, places.len() as u32, .release);
}

/// 同一个文件再开一个普通的句柄（不是 overlapped 的，有自己的位置，从 at 起），给子进程用；自己关
pub fn plain_file(f: File, access: u32, at: u64) ?File {
    const h = ReOpenFile(#ptr_from_int(*anyopaque, f.handle as usize), access, 7, 0) ?? return null; // 读写删都共享，同打开时的
    if (#int_from_ptr(h) == ~(0 as usize)) return null;
    if (at != 0) _ = SetFilePointerEx(h, at as i64, null, 0);
    return File{ .handle = #int_from_ptr(h) as i64 };
}

// JOBOBJECT_EXTENDED_LIMIT_INFORMATION：只用 flags，别的都是 0
const JobLimits = struct {
    times: [2]i64 = #splat([2]i64, 0),
    flags: u32 = 0,
    working_set: [2]usize = #splat([2]usize, 0),
    processes: u32 = 0,
    affinity: usize = 0,
    priority: u32 = 0,
    scheduling: u32 = 0,
    io: [6]u64 = #splat([6]u64, 0),
    memory: [4]usize = #splat([4]usize, 0),
};

extern fn SetInformationJobObject(job: ?*anyopaque, kind: i32, info: *const JobLimits, size: u32) i32;
extern fn GetExitCodeProcess(h: ?*anyopaque, code: *u32) i32;
extern fn ReOpenFile(h: *anyopaque, access: u32, share: u32, flags: u32) ?*anyopaque;
extern fn SetFilePointerEx(h: *anyopaque, off: i64, out: ?*i64, from: u32) i32;

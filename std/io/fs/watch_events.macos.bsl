// 文件监视按系统的部分（watch.bsl 的 Watcher 用）：macOS 的 FSEvents（2026-12-28；以前报 unsupported）。
// （Windows 的在 watch_events.windows.bsl，Linux、安卓的 inotify 在 watch_events.posix.bsl）
//
// 用的是系统的框架 CoreServices：运行时打开、按名字找函数，编译时不用带框架。系统在自己的线程（一条串行的 dispatch 队列）上回调，
// 那边把每个事件写成一条记录放进管道，Watcher 从管道的读端读（事件版等它可读，readiness.posix.bsl）。kqueue 要给每个文件开一个句柄，
// 几千个文件就到上限，成熟的（chokidar、Rust 的 notify）在 macOS 上也都用 FSEvents。
// 一条记录：u32 是哪种（ChangeKind 的数）、u32 路径多长、相对监视的目录的路径。最多 512 个字节（PIPE_BUF）：不会写进去半条；
// 更长的路径报 overflow（让用的人重新扫）。

import std.core.mem;
import std.heap;
import std.sys;
import std.sys.posix;

const most_path: usize = 480;

// 一个 Watcher 的：回调里只看它，停了、队列排空了才放
const Stream = struct {
    lib: sys.Library,
    stream: *anyopaque,
    queue: *anyopaque,
    out: i32, // 管道的写端
    recursive: bool,
    root: []u8, // 真实的全路径（FSEvents 报的是解开符号链接的），不带末尾的 /
};

const Callback = *fn (*anyopaque, *Stream, usize, [*]const [*:0]const u8, [*]const u32, [*]const u64) void;
const Context = struct { version: isize, info: *Stream, retain: usize, release: usize, describe: usize };

pub fn watch_start(w: *Watcher) !void {
    const a = heap.gpa();
    var z: [1025]u8 = undefined;
    const given: []const u8 = if (w.root.len == 0) "." else w.root; // 空的是当前目录，同别的系统
    if (given.len > 1024) return error.invalid_path;
    mem.copy(z[0..given.len], given);
    z[given.len] = 0;
    var real: [1024]u8 = undefined;
    const found = realpath(z[0..].ptr as [*:0]const u8, &real) ?? return error.not_found;
    var lib = sys.Library.open("/System/Library/Frameworks/CoreServices.framework/CoreServices")
        catch return error.unsupported;
    errdefer lib.deinit();
    const string = try lib.require(*fn (?*anyopaque, [*:0]const u8, u32) ?*anyopaque, "CFStringCreateWithCString");
    const array = try lib.require(
        *fn (?*anyopaque, *const ?*anyopaque, isize, ?*anyopaque) ?*anyopaque, "CFArrayCreate"
    );
    const let_go = try lib.require(*fn (*anyopaque) void, "CFRelease");
    const create = try lib.require(
        *fn (?*anyopaque, Callback, *const Context, *anyopaque, u64, f64, u32) ?*anyopaque, "FSEventStreamCreate"
    );
    const use_queue = try lib.require(*fn (*anyopaque, *anyopaque) void, "FSEventStreamSetDispatchQueue");
    const start = try lib.require(*fn (*anyopaque) u8, "FSEventStreamStart");

    var fds: [2]i32 = .{ -1, -1 };
    if (posix.pipe_cloexec(&fds) != 0) return error.system_resources;
    w.handle = fds[0] as i64; // Watcher 收尾时关
    errdefer _ = close(fds[1]);
    _ = fcntl(fds[1], 73, 1); // F_SETNOSIGPIPE：读端先关了，写的那边拿到 EPIPE、不收信号

    const s = mem.create(a, Stream);
    errdefer mem.destroy(a, s);
    var long: usize = 0;
    while (found[long] != 0) long += 1;
    const root = mem.dupe(a, u8, found[0..long]);
    errdefer mem.free(a, root);
    const path = string(null, found, 0x0800_0100) ?? return error.invalid_path; // kCFStringEncodingUTF8
    defer let_go(path);
    const paths = array(null, &(path as ?*anyopaque), 1, null) ?? return error.out_of_memory;
    defer let_go(paths);
    const queue = dispatch_queue_create("basalt.watch", null) ?? return error.system_resources;
    errdefer dispatch_release(queue);
    const ctx = Context{ .version = 0, .info = s, .retain = 0, .release = 0, .describe = 0 };
    // 从现在起、攒 20 毫秒、按文件报、第一个马上报、监视的目录自己没了也报
    const stream = create(null, on_events, &ctx, paths, 0xFFFF_FFFF_FFFF_FFFF, 0.02, 0x10 | 0x2 | 0x4)
        ?? return error.system_resources;
    s.* = .{ .lib, .stream, .queue, .out = fds[1], .recursive = w.recursive, .root };
    w.os = #int_from_ptr(s);
    use_queue(stream, queue);
    if (start(stream) == 0) return error.system_resources;
}

// Watcher 已经关了读端：正卡在写上的回调会带着 EPIPE 出来；排空队列以后再没有回调，才能放
pub fn watch_stop(w: *Watcher) void {
    if (w.os == 0) return;
    const s = #ptr_from_int(*Stream, w.os);
    w.os = 0;
    for name in [_][:0]const u8{ "FSEventStreamStop", "FSEventStreamInvalidate" } {
        if (s.lib.symbol(*fn (*anyopaque) void, name)) |f| f(s.stream);
    }
    dispatch_sync_f(s.queue, null, nothing);
    if (s.lib.symbol(*fn (*anyopaque) void, "FSEventStreamRelease")) |f| f(s.stream);
    dispatch_release(s.queue);
    _ = close(s.out);
    s.lib.deinit();
    const a = heap.gpa();
    mem.free(a, s.root);
    mem.destroy(a, s);
}

fn nothing(ctx: ?*anyopaque) void { _ = ctx; }

// 系统的线程上：把一批事件写进管道
fn on_events(
    stream: *anyopaque, s: *Stream, n: usize, paths: [*]const [*:0]const u8, flags: [*]const u32, ids: [*]const u64
) void {
    _ = stream;
    _ = ids;
    for i in [0..n) {
        const f = flags[i];
        if (f & 0x7 != 0) { // MustScanSubDirs、UserDropped、KernelDropped：攒不下，丢了一些
            record(s, .overflow, "");
            continue;
        }
        var len: usize = 0;
        while (paths[i][len] != 0) len += 1;
        const full = paths[i][0..len];
        if (f & 0x20 != 0) { // RootChanged：监视的目录自己被删、改名
            if (access(paths[i], 0) != 0) record(s, .deleted, "");
            continue;
        }
        if (!full.starts_with(s.root) or full.len <= s.root.len + 1 or full[s.root.len] != '/') continue;
        const rel = full[s.root.len + 1 ..];
        if (!s.recursive and rel.index_of_byte('/') != null) continue;
        // 同一个文件挨着的几次改动合在一起报（新建又写的、改名过来又删掉的，几个标志都有）：照现在还在不在分。
        // 不在了的先看有没有“删了”（ItemRemoved）：只看改名的话，改名来的文件被删永远报不出来（2026-12-28 的 CI 上等了十分钟）
        const there = access(paths[i], 0) == 0;
        const renamed = f & 0x800 != 0; // ItemRenamed
        if (!there) record(s, if (renamed and f & 0x200 == 0) .renamed_from else .deleted, rel)
        else if (renamed) record(s, .renamed_to, rel)
        else {
            if (f & 0x100 != 0) record(s, .created, rel); // ItemCreated
            if (f & 0x1000 != 0) record(s, .modified, rel); // ItemModified（只改了权限、扩展属性的不报）
        }
    }
}

fn record(s: *Stream, kind0: ChangeKind, path0: []const u8) void {
    const fits = path0.len <= most_path;
    const kind: ChangeKind = if (fits) kind0 else .overflow;
    const path = if (fits) path0 else "";
    var b: [8 + most_path]u8 = undefined;
    mem.write(u32, b[0..].ptr, kind as u32, mem.native);
    mem.write(u32, b[4..].ptr, path.len as u32, mem.native);
    mem.copy(b[8..][0..path.len], path);
    _ = write(s.out, b[0..].ptr, 8 + path.len); // 管道满了在这里等：系统那边替我们攒着
}

// 从 w.buf 里取一条记录：路径放进 w.path，给出哪种变化
pub fn watch_take(w: *Watcher) !?ChangeKind {
    const bytes = #ptr_from_int([*]u8, #int_from_ptr(w.buf.ptr));
    const p = bytes + w.at;
    const kind = mem.read(u32, p, mem.native);
    const len = mem.read(u32, p + 4, mem.native) as usize;
    w.path.clear();
    w.path.append_slice(w.a, p[8 .. 8 + len]);
    w.at += 8 + len;
    return kind as ChangeKind;
}

extern fn realpath(path: [*:0]const u8, out: *[1024]u8) ?[*:0]u8;
extern fn access(path: [*:0]const u8, mode: i32) i32;
extern fn close(fd: i32) i32;
extern fn write(fd: i32, data: [*]const u8, n: usize) isize;
extern fn fcntl(fd: i32, cmd: i32, ...) i32;
extern fn dispatch_queue_create(name: [*:0]const u8, attr: ?*anyopaque) ?*anyopaque;
extern fn dispatch_release(q: *anyopaque) void;
extern fn dispatch_sync_f(q: *anyopaque, ctx: ?*anyopaque, f: *fn (?*anyopaque) void) void;

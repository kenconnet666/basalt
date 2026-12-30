//*
文件监视（std.md 第 3.3 节）：监视一个目录（recursive 连子目录）里文件的新建、修改、删除、改名，热重载、资源热加载用。

    var w = try io.Watcher.init(fs, a, "assets", .{ .recursive = true });
    // 用完后调用 w.deinit(fs)，提前返回也要释放。
    while (true) {
        const c = try w.next(fs);                  // 等下一个变化（事件版让出协程）
        if (c.kind == .overflow) rescan();         // 来不及记：重新扫一遍
        else reload(c.path);                       // 相对监视的目录，用 / 分隔；下一次 next 以前有效
    }

按系统的部分在 watch_events.windows.bsl / watch_events.posix.bsl（Linux、安卓）/ watch_events.macos.bsl。
Windows：ReadDirectoryChangesW（事件版 overlapped、接完成端口）；Linux：inotify（递归时给每个子目录加监视，新建的目录也补上；
事件版用 io_uring 读）。macOS：FSEvents（一份管整棵子树，系统在自己的线程上报，经管道交过来）。同一批里连着的同一个文件的同一种变化只报一次（Windows 写一次文件常报好几个 modified）。
边界（自己定的）：修改在 Linux 上按 IN_MODIFY 报（写的中途也会报，要等写完的话看 IN_CLOSE_WRITE 以后再加）；
系统的缓冲满了报一次 .overflow（之前的变化丢了，要重新扫）；被监视的目录本身被删、改名报 .deleted / 不再有事件。
*//

import std.core.mem;
import std.core.collections.{RawList, HashMap};
import builtin;
import std.core.fmt;
import std.core.time;
import std.core.testing;
import std.thread;
import ..process.{temp_dir};

pub const ChangeKind = enum { created, modified, deleted, renamed_from, renamed_to, overflow };

// 一个变化：path 相对监视的目录（用 / 分隔），下一次 next 以前有效；overflow 的 path 是空的
pub const Change = struct { kind: ChangeKind, path: []const u8 };

pub const WatchOptions = struct {
    recursive: bool = false,
};

pub const Watcher = struct {
    a: mem.Allocator,
    handle: i64, // Windows：目录的句柄；Linux：inotify 的 fd
    recursive: bool,
    buf: []u64, // 系统写进来的原始事件（按 8 字节对齐）
    have: usize, // buf 里有几个字节
    at: usize, // 下一个事件的偏移
    path: RawList(u8), // 刚报的那个变化的路径
    last_kind: ChangeKind,
    last_path: RawList(u8), // 这一批里上一个报过的（去重）
    root: []u8, // Linux：监视的目录（递归时补监视用）
    dirs: HashMap(i32, []u8), // Linux：监视号 → 相对的目录（根是空的）
    os: usize = 0, // macOS：FSEvents 的那一份（watch_events.macos.bsl 的 Stream）

    pub fn init(io: Io, a: mem.Allocator, dir: []const u8, opts: WatchOptions = .{}) !Watcher {
        const buf = mem.alloc(a, u64, 8192); // 64 KB
        errdefer mem.free(a, buf);
        const root = mem.dupe(a, u8, dir);
        errdefer mem.free(a, root);
        var w = Watcher{
            .a,
            .handle = try io.watch_open(dir),
            .recursive = opts.recursive,
            .buf,
            .have = 0,
            .at = 0,
            .path = .{},
            .last_kind = .overflow,
            .last_path = .{},
            .root,
            .dirs = .{},
        };
        errdefer w.release(io); // buf、root 由上面的 errdefer 放
        try watch_start(&w); // 按系统：watch_events.*.bsl（Linux、安卓给目录加 inotify 的监视）
        return w;
    }

    pub fn deinit(self: *Watcher, io: Io) void {
        mem.free(self.a, self.buf);
        mem.free(self.a, self.root);
        self.release(io);
    }

    // 关掉句柄、放掉 buf 和 root 以外的（init 出错时 buf、root 由它们自己的 errdefer 放）
    fn release(self: *Watcher, io: Io) void {
        io.close(File{ .handle = self.handle });
        watch_stop(self);
        self.path.deinit(self.a);
        self.last_path.deinit(self.a);
        var it = self.dirs.iter();
        while (it.next()) |e| mem.free(self.a, e.value);
        self.dirs.deinit(self.a);
    }

    // 等下一个变化
    pub fn next(self: *Watcher, io: Io) !Change {
        while (true) {
            if (self.at < self.have) {
                if (try self.take()) |c| return c;
                continue;
            }
            self.at = 0;
            self.last_kind = .overflow; // 新的一批：不跟上一批去重
            self.have = try io.watch_read(
                self.handle, #ptr_from_int([*]u8, #int_from_ptr(self.buf.ptr))[0 .. self.buf.len * 8], self.recursive
            );
            if (self.have == 0) return Change{ .kind = .overflow, .path = "" }; // 系统的缓冲满了，之前的变化丢了
        }
    }

    /// 已经读进来、还没给出去的有多少（字节）：存一次盘常来好几条，while (w.buffered() != 0) { _ = try w.next(io); } 把这一批都拿走
    pub fn buffered(self: *const Watcher) usize {
        return self.have - self.at;
    }

    // 从 buf 里取一个事件（跳过的返回 null）：按系统解析（watch_events.*.bsl 填好 path、给出哪种变化），这里去重
    fn take(self: *Watcher) !?Change {
        const kind = (try watch_take(self)) ?? return null;
        if (kind == .overflow) return Change{ .kind = .overflow, .path = "" };
        return self.emit(kind);
    }

    // 和这一批里上一个报的一样就不报
    fn emit(self: *Watcher, kind: ChangeKind) ?Change {
        if (kind == self.last_kind and self.path.items == self.last_path.items) return null;
        self.last_kind = kind;
        self.last_path.clear();
        self.last_path.append_slice(self.a, self.path.items);
        return Change{ .kind, .path = self.path.items };
    }
};

test "注册监视以后、第一次 next 以前的变化也报" {
    if (builtin.os != .windows and builtin.os != .linux and builtin.os != .macos) return;
    const a = testing.allocator();
    const fs = blocking();
    const tmp = try temp_dir(a);
    defer mem.free(a, tmp);
    const dir = fmt.alloc_print(a, $"{tmp}/basalt-watch-{time.Instant.now().ns}");
    defer mem.free(a, dir);
    try fs.make_path(dir);
    defer fs.delete_tree(a, dir) catch {};
    var w = try Watcher.init(fs, a, dir, .{});
    defer w.deinit(fs);
    const file = fmt.alloc_print(a, $"{dir}/early.txt");
    defer mem.free(a, file);
    try write_file(fs, file, "x");
    thread.sleep(.from_ms(30));
    const first = try w.next(fs);
    try #expect(first.kind == .created and first.path == "early.txt");
}

test "连子目录一起看：新建、改名、删，路径相对监视的目录" {
    if (builtin.os != .windows and builtin.os != .linux and builtin.os != .macos) return;
    const a = testing.allocator();
    const fs = blocking();
    const tmp = try temp_dir(a);
    defer mem.free(a, tmp);
    const dir = fmt.alloc_print(a, $"{tmp}/basalt-watch-deep-{time.Instant.now().ns}");
    defer mem.free(a, dir);
    const sub = fmt.alloc_print(a, $"{dir}/sub");
    defer mem.free(a, sub);
    try fs.make_path(sub);
    defer fs.delete_tree(a, dir) catch {};
    var w = try Watcher.init(fs, a, dir, .{ .recursive = true });
    defer w.deinit(fs);
    const from = fmt.alloc_print(a, $"{sub}/a.txt");
    defer mem.free(a, from);
    const to = fmt.alloc_print(a, $"{sub}/b.txt");
    defer mem.free(a, to);
    try write_file(fs, from, "x");
    try wait_for(&w, fs, .created, "sub/a.txt");
    try fs.rename(from, to);
    try wait_for(&w, fs, .renamed_to, "sub/b.txt");
    try fs.delete(to);
    try wait_for(&w, fs, .deleted, "sub/b.txt");
    // 目录改了名：里面的照新名字报（Linux 按监视号认，以前还报旧的路径）
    const moved = fmt.alloc_print(a, $"{dir}/moved");
    defer mem.free(a, moved);
    try fs.rename(sub, moved);
    try wait_for(&w, fs, .renamed_to, "moved");
    const later = fmt.alloc_print(a, $"{moved}/c.txt");
    defer mem.free(a, later);
    try write_file(fs, later, "x");
    try wait_for(&w, fs, .created, "moved/c.txt");
}

// 等到这一条（中间别的变化——modified、renamed_from、目录自己的——各系统不一样，跳过）
test fn wait_for(w: *Watcher, fs: Io, kind: ChangeKind, path: []const u8) !void {
    for _ in [0..50) {
        const c = try w.next(fs);
        if (c.kind == kind and c.path == path) return;
    }
    return error.not_seen;
}

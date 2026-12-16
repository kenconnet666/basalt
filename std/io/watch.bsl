//*
文件监视（std.md 第 3.3 节）：监视一个目录（recursive 连子目录）里文件的新建、修改、删除、改名，热重载、资源热加载用。

    var w = try io.Watcher.init(fs, a, "assets", .{ .recursive = true });
    // 用完后调用 w.deinit(fs)，提前返回也要释放。
    while (true) {
        const c = try w.next(fs);                  // 等下一个变化（事件版让出协程）
        if (c.kind == .overflow) rescan();         // 来不及记：重新扫一遍
        else reload(c.path);                       // 相对监视的目录，用 / 分隔；下一次 next 以前有效
    }

按系统解析事件的部分在 watch_events.windows.bsl / watch_events.linux.bsl（macOS 还没做：watch_events.bsl 报 unsupported）。
Windows：ReadDirectoryChangesW（事件版 overlapped、接完成端口）；Linux：inotify（递归时给每个子目录加监视，新建的目录也补上；
事件版用 io_uring 读）。同一批里连着的同一个文件的同一种变化只报一次（Windows 写一次文件常报好几个 modified）。
边界（自己定的）：修改在 Linux 上按 IN_MODIFY 报（写的中途也会报，要等写完的话看 IN_CLOSE_WRITE 以后再加）；
系统的缓冲满了报一次 .overflow（之前的变化丢了，要重新扫）；被监视的目录本身被删、改名报 .deleted / 不再有事件。
*//

import std.core.mem;
import std.core.collections.{List, HashMap};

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
    path: List(u8), // 刚报的那个变化的路径
    last_kind: ChangeKind,
    last_path: List(u8), // 这一批里上一个报过的（去重）
    root: []u8, // Linux：监视的目录（递归时补监视用）
    dirs: HashMap(i32, []u8), // Linux：监视号 → 相对的目录（根是空的）

    pub fn init(io: Io, a: mem.Allocator, dir: []const u8, opts: WatchOptions) FsError!Watcher {
        const buf = mem.alloc(a, u64, 8192) catch return error.out_of_memory; // 64 KB
        const root = mem.dupe(a, u8, dir) catch { mem.free(a, buf); return error.out_of_memory; };
        const outcome: FsError!Watcher = finish: {
            var w = Watcher{
                .a,
                .handle = io.watch_open(dir) catch |err| break :finish err,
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
            watch_start(&w) catch |e| { // 按系统：watch_events.*.bsl（Linux、安卓给目录加 inotify 的监视）
                w.release(io); // buf、root 由失败分支释放
                break :finish e;
            };
            break :finish w;
        };
        if (outcome) |_| {} else |_| { mem.free(a, root); mem.free(a, buf); }
        return outcome;
    }

    pub fn deinit(self: *Watcher, io: Io) void {
        mem.free(self.a, self.buf);
        mem.free(self.a, self.root);
        self.release(io);
    }

    // 关掉句柄、放掉 buf 和 root 以外的（init 出错时 buf、root 由失败分支释放）
    fn release(self: *Watcher, io: Io) void {
        io.close(File{ .handle = self.handle });
        self.path.deinit(self.a);
        self.last_path.deinit(self.a);
        var it = self.dirs.iter();
        while (it.next()) |e| mem.free(self.a, e.value);
        self.dirs.deinit(self.a);
    }

    // 等下一个变化
    pub fn next(self: *Watcher, io: Io) FsError!Change {
        while (true) {
            if (self.at < self.have) {
                if (self.take() catch |err| return err) |c| return c;
                continue;
            }
            self.at = 0;
            self.last_kind = .overflow; // 新的一批：不跟上一批去重
            self.have = io.watch_read(self.handle, #ptr_from_int([*]u8, #int_from_ptr(self.buf.ptr))[0 .. self.buf.len * 8], self.recursive) catch |err| return err;
            if (self.have == 0) return Change{ .kind = .overflow, .path = "" }; // 系统的缓冲满了，之前的变化丢了
        }
    }

    // 从 buf 里取一个事件（跳过的返回 null）：按系统解析（watch_events.*.bsl 填好 path、给出哪种变化），这里去重
    fn take(self: *Watcher) FsError!?Change {
        const kind = (watch_take(self) catch |err| return err) orelse return null;
        if (kind == .overflow) return Change{ .kind = .overflow, .path = "" };
        return self.emit(kind);
    }

    // 和这一批里上一个报的一样就不报
    fn emit(self: *Watcher, kind: ChangeKind) FsError!?Change {
        if (kind == self.last_kind and self.path.items == self.last_path.items) return null;
        self.last_kind = kind;
        self.last_path.clear();
        self.last_path.append_slice(self.a, self.path.items) catch return error.out_of_memory;
        return Change{ .kind, .path = self.path.items };
    }
};

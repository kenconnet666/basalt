//! 文件监视（std.md 第 3.3 节）：监视一个目录（recursive 连子目录）里文件的新建、修改、删除、改名，热重载、资源热加载用。
//!
//!     var w = try io.Watcher.init(fs, a, "assets", .{ .recursive = true });
//!     defer w.deinit(fs);
//!     while (true) {
//!         const c = try w.next(fs);                  // 等下一个变化（事件版让出协程）
//!         if (c.kind == .overflow) rescan();         // 来不及记：重新扫一遍
//!         else reload(c.path);                       // 相对监视的目录，用 / 分隔；下一次 next 以前有效
//!     }
//!
//! Windows：ReadDirectoryChangesW（事件版 overlapped、接完成端口）；Linux：inotify（递归时给每个子目录加监视，新建的目录也补上；
//! 事件版用 io_uring 读）。同一批里连着的同一个文件的同一种变化只报一次（Windows 写一次文件常报好几个 modified）。
//! 边界（自己定的）：修改在 Linux 上按 IN_MODIFY 报（写的中途也会报，要等写完的话看 IN_CLOSE_WRITE 以后再加）；
//! 系统的缓冲满了报一次 .overflow（之前的变化丢了，要重新扫）；被监视的目录本身被删、改名报 .deleted / 不再有事件。

import builtin;
import std.mem;
import std.collections.{List, HashMap};
import std.io.{Io, File, FsError, DirEntry};

pub const ChangeKind = enum { created, modified, deleted, renamed_from, renamed_to, overflow };

/// 一个变化：path 相对监视的目录（用 / 分隔），下一次 next 以前有效；overflow 的 path 是空的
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
        errdefer mem.free(a, buf);
        const root = mem.dupe(a, u8, dir) catch return error.out_of_memory;
        errdefer mem.free(a, root);
        var w = Watcher{
            .a = a,
            .handle = try io.watch_open(dir),
            .recursive = opts.recursive,
            .buf = buf,
            .have = 0,
            .at = 0,
            .path = .{},
            .last_kind = .overflow,
            .last_path = .{},
            .root = root,
            .dirs = .{},
        };
        if (builtin.os != .windows) {
            w.add_dir("") catch |e| {
                w.deinit(io);
                return e;
            };
        }
        return w;
    }

    pub fn deinit(self: *Watcher, io: Io) void {
        io.close(File{ .handle = self.handle });
        mem.free(self.a, self.buf);
        mem.free(self.a, self.root);
        self.path.deinit(self.a);
        self.last_path.deinit(self.a);
        var it = self.dirs.iter();
        while (it.next()) |e| mem.free(self.a, e.value);
        self.dirs.deinit(self.a);
    }

    /// 等下一个变化
    pub fn next(self: *Watcher, io: Io) FsError!Change {
        while (true) {
            if (self.at < self.have) {
                if (try self.take()) |c| return c;
                continue;
            }
            self.at = 0;
            self.last_kind = .overflow; // 新的一批：不跟上一批去重
            self.have = try io.watch_read(self.handle, #ptr_from_int([*]u8, #int_from_ptr(self.buf.ptr))[0 .. self.buf.len * 8], self.recursive);
            if (self.have == 0) return Change{ .kind = .overflow, .path = "" }; // 系统的缓冲满了，之前的变化丢了
        }
    }

    // 从 buf 里取一个事件（跳过的返回 null）
    fn take(self: *Watcher) FsError!?Change {
        const bytes = #ptr_from_int([*]u8, #int_from_ptr(self.buf.ptr));
        if (builtin.os == .windows) {
            // FILE_NOTIFY_INFORMATION：下一个的偏移、动作、名字的字节数、UTF-16 的名字
            const p = bytes + self.at;
            const next_off = read_u32(p, 0);
            const action = read_u32(p, 4);
            const name_bytes = read_u32(p, 8);
            self.at = if (next_off == 0) self.have else self.at + (next_off as usize);
            const kind: ChangeKind = switch (action) {
                1 => .created,
                2 => .deleted,
                3 => .modified,
                4 => .renamed_from,
                5 => .renamed_to,
                else => return null,
            };
            try self.set_path_wide(p + 12, (name_bytes / 2) as usize);
            return self.emit(kind);
        } else {
            // struct inotify_event：监视号、掩码、cookie、名字的长度（含补齐的 0）、名字
            const p = bytes + self.at;
            const wd = read_u32(p, 0) as i32;
            const mask = read_u32(p, 4);
            const len = read_u32(p, 12) as usize;
            self.at += 16 + len;
            if (mask & 0x4000 != 0) return Change{ .kind = .overflow, .path = "" }; // IN_Q_OVERFLOW
            var name_len: usize = 0;
            while (name_len < len and p[16 + name_len] != 0) name_len += 1;
            const dir = self.dirs.get(wd) orelse return null; // 已经撤掉的监视（IN_IGNORED 之类）
            self.path.clear();
            self.path.append_slice(self.a, dir) catch return error.out_of_memory;
            if (name_len > 0) {
                if (dir.len > 0) self.path.push(self.a, '/') catch return error.out_of_memory;
                self.path.append_slice(self.a, p[16 .. 16 + name_len]) catch return error.out_of_memory;
            }
            const is_dir = mask & 0x40000000 != 0; // IN_ISDIR
            var kind: ChangeKind = .modified;
            if (mask & 0x100 != 0) { // IN_CREATE
                kind = .created;
                if (is_dir and self.recursive) {
                    const rel = mem.dupe(self.a, u8, self.path.items) catch return error.out_of_memory;
                    defer mem.free(self.a, rel);
                    self.add_dir(rel) catch {}; // 新目录：补上监视（来不及的、没权限的不管）
                }
            } else if (mask & 0x200 != 0) {
                kind = .deleted; // IN_DELETE
            } else if (mask & 0x40 != 0) {
                kind = .renamed_from; // IN_MOVED_FROM
            } else if (mask & 0x80 != 0) {
                kind = .renamed_to; // IN_MOVED_TO
            } else if (mask & 0x400 != 0) {
                kind = .deleted; // IN_DELETE_SELF：监视的目录自己没了
            } else if (mask & 0x2 == 0) {
                return null; // 只认 IN_MODIFY 当修改
            }
            return self.emit(kind);
        }
    }

    // 和这一批里上一个报的一样就不报
    fn emit(self: *Watcher, kind: ChangeKind) FsError!?Change {
        if (kind == self.last_kind and mem.eql(self.path.items, self.last_path.items)) return null;
        self.last_kind = kind;
        self.last_path.clear();
        self.last_path.append_slice(self.a, self.path.items) catch return error.out_of_memory;
        return Change{ .kind = kind, .path = self.path.items };
    }

    // Windows：UTF-16 的相对路径（\ 分隔）→ UTF-8（/ 分隔）放进 path
    fn set_path_wide(self: *Watcher, p: [*]const u8, units: usize) FsError!void {
        self.path.clear();
        var i: usize = 0;
        while (i < units) : (i += 1) {
            var cp: u32 = (p[2 * i] as u32) | ((p[2 * i + 1] as u32) << 8);
            if (cp >= 0xD800 and cp < 0xDC00 and i + 1 < units) { // 代理对
                const lo: u32 = (p[2 * i + 2] as u32) | ((p[2 * i + 3] as u32) << 8);
                cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                i += 1;
            }
            if (cp == '\\') cp = '/';
            var enc: [4]u8 = undefined;
            var n: usize = 1;
            if (cp < 0x80) {
                enc[0] = cp as u8;
            } else if (cp < 0x800) {
                enc[0] = (0xC0 | (cp >> 6)) as u8;
                enc[1] = (0x80 | (cp & 0x3F)) as u8;
                n = 2;
            } else if (cp < 0x10000) {
                enc[0] = (0xE0 | (cp >> 12)) as u8;
                enc[1] = (0x80 | ((cp >> 6) & 0x3F)) as u8;
                enc[2] = (0x80 | (cp & 0x3F)) as u8;
                n = 3;
            } else {
                enc[0] = (0xF0 | (cp >> 18)) as u8;
                enc[1] = (0x80 | ((cp >> 12) & 0x3F)) as u8;
                enc[2] = (0x80 | ((cp >> 6) & 0x3F)) as u8;
                enc[3] = (0x80 | (cp & 0x3F)) as u8;
                n = 4;
            }
            self.path.append_slice(self.a, enc[0..n]) catch return error.out_of_memory;
        }
    }

    // Linux：给 root/rel 加监视（递归时连它下面的目录）
    fn add_dir(self: *Watcher, rel: []const u8) FsError!void {
        var full: List(u8) = .{};
        defer full.deinit(self.a);
        full.append_slice(self.a, self.root) catch return error.out_of_memory;
        if (rel.len > 0) {
            full.push(self.a, '/') catch return error.out_of_memory;
            full.append_slice(self.a, rel) catch return error.out_of_memory;
        }
        const wd = try watch_add_path(self.handle, full.items);
        if (self.dirs.get(wd) == null) {
            const copy = mem.dupe(self.a, u8, rel) catch return error.out_of_memory;
            self.dirs.put(self.a, wd, copy) catch {
                mem.free(self.a, copy);
                return error.out_of_memory;
            };
        }
        if (!self.recursive) return;
        const entries = try read_dir_path(self.a, full.items);
        defer free_dir(self.a, entries);
        for (entries) |e| {
            if (!e.is_dir) continue;
            var sub: List(u8) = .{};
            defer sub.deinit(self.a);
            sub.append_slice(self.a, rel) catch return error.out_of_memory;
            if (rel.len > 0) sub.push(self.a, '/') catch return error.out_of_memory;
            sub.append_slice(self.a, e.name) catch return error.out_of_memory;
            try self.add_dir(sub.items);
        }
    }
};

fn read_u32(p: [*]const u8, off: usize) u32 {
    return (p[off] as u32) | ((p[off + 1] as u32) << 8) | ((p[off + 2] as u32) << 16) | ((p[off + 3] as u32) << 24);
}

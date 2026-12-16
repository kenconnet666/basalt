// 文件监视按系统的部分（watch.bsl 的 Watcher 用）：Linux 的 inotify（递归时给每个子目录加监视，新建的目录也补上）
// （Windows 的在 watch_events.windows.bsl，别的系统的在 watch_events.bsl）

import std.core.mem;
import std.core.collections.{List};

// 开始监视：给根目录（递归时连它下面的）加 inotify 的监视
pub fn watch_start(w: *Watcher) FsError!void {
    add_dir(w, "") catch |err| return err;
}

// 从 w.buf 里解析一个 inotify_event：路径放进 w.path，给出哪种变化；不报的给 null
pub fn watch_take(w: *Watcher) FsError!?ChangeKind {
    const bytes = #ptr_from_int([*]u8, #int_from_ptr(w.buf.ptr));
    // struct inotify_event：监视号、掩码、cookie、名字的长度（含补齐的 0）、名字
    const p = bytes + w.at;
    const wd = read_u32(p, 0) as i32;
    const mask = read_u32(p, 4);
    const len = read_u32(p, 12) as usize;
    w.at += 16 + len;
    if (mask & 0x4000 != 0) return .overflow; // IN_Q_OVERFLOW
    var name_len: usize = 0;
    while (name_len < len and p[16 + name_len] != 0) name_len += 1;
    const dir = w.dirs.get(wd) orelse return null; // 已经撤掉的监视（IN_IGNORED 之类）
    w.path.clear();
    w.path.append_slice(w.a, dir) catch return error.out_of_memory;
    if (name_len > 0) {
        if (dir.len > 0) w.path.push(w.a, '/') catch return error.out_of_memory;
        w.path.append_slice(w.a, p[16 .. 16 + name_len]) catch return error.out_of_memory;
    }
    const is_dir = mask & 0x40000000 != 0; // IN_ISDIR
    var kind: ChangeKind = .modified;
    if (mask & 0x100 != 0) { // IN_CREATE
        kind = .created;
        if (is_dir and w.recursive) {
            const rel = mem.dupe(w.a, u8, w.path.items) catch return error.out_of_memory;
            add_dir(w, rel) catch {}; // 新目录：补上监视（来不及的、没权限的不管）
            mem.free(w.a, rel);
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
    return kind;
}

// Linux：给 root/rel 加监视（递归时连它下面的目录）
fn add_dir(w: *Watcher, rel: []const u8) FsError!void {
    var full: List(u8) = .{};
    full.append_slice(w.a, w.root) catch { full.deinit(w.a); return error.out_of_memory; };
    if (rel.len > 0) {
        full.push(w.a, '/') catch { full.deinit(w.a); return error.out_of_memory; };
        full.append_slice(w.a, rel) catch { full.deinit(w.a); return error.out_of_memory; };
    }
    const wd = watch_add_path(w.handle, full.items) catch |err| { full.deinit(w.a); return err; };
    if (w.dirs.get(wd) == null) {
        const copy = mem.dupe(w.a, u8, rel) catch { full.deinit(w.a); return error.out_of_memory; };
        w.dirs.put(w.a, wd, copy) catch {
            mem.free(w.a, copy);
            full.deinit(w.a);
            return error.out_of_memory;
        };
    }
    if (!w.recursive) { full.deinit(w.a); return; };
    const entries = read_dir_path(w.a, full.items) catch |err| { full.deinit(w.a); return err; };
    const failed_with: ?FsError = finish: {
        for (entries) |e| {
            if (!e.is_dir) continue;
            var sub: List(u8) = .{};
            sub.append_slice(w.a, rel) catch { sub.deinit(w.a); break :finish error.out_of_memory; };
            if (rel.len > 0) sub.push(w.a, '/') catch { sub.deinit(w.a); break :finish error.out_of_memory; };
            sub.append_slice(w.a, e.name) catch { sub.deinit(w.a); break :finish error.out_of_memory; };
            add_dir(w, sub.items) catch |err| { sub.deinit(w.a); break :finish err; };
            sub.deinit(w.a);
        }
        break :finish null;
    };
    free_dir(w.a, entries);
    full.deinit(w.a);
    if (failed_with) |failure| return failure;
}

// 本机字节序的 u32（inotify_event、FILE_NOTIFY_INFORMATION 都是本机的；地址不一定对齐）
fn read_u32(p: [*]const u8, off: usize) u32 {
    return mem.read(u32, p + off, mem.native);
}

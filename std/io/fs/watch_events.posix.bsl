// 文件监视按系统的部分（watch.bsl 的 Watcher 用）：Linux 的 inotify（递归时给每个子目录加监视，新建的目录也补上）
// （Windows 的在 watch_events.windows.bsl，别的系统的在 watch_events.bsl）

import std.core.mem;
import std.core.collections.{List};

// 开始监视：给根目录（递归时连它下面的）加 inotify 的监视
pub fn watch_start(w: *Watcher) !void {
    try add_dir(w, "");
}

// 只有 macOS 要（FSEvents 的那一份）
pub fn watch_stop(w: *Watcher) void { _ = w; }

// 从 w.buf 里解析一个 inotify_event：路径放进 w.path，给出哪种变化；不报的给 null
pub fn watch_take(w: *Watcher) !?ChangeKind {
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
    const dir = w.dirs.get(wd);
    if (dir == null) return null; // 已经撤掉的监视（IN_IGNORED 之类）
    w.path.clear();
    w.path.append_slice(w.a, dir);
    if (name_len > 0) {
        if (dir.len > 0) w.path.push(w.a, '/');
        w.path.append_slice(w.a, p[16 .. 16 + name_len]);
    }
    const is_dir = mask & 0x40000000 != 0; // IN_ISDIR
    var kind: ChangeKind = .modified;
    if (mask & 0x100 != 0) { // IN_CREATE
        kind = .created;
        if (is_dir) new_dir(w);
    } else if (mask & 0x200 != 0) {
        kind = .deleted; // IN_DELETE
    } else if (mask & 0x40 != 0) {
        kind = .renamed_from; // IN_MOVED_FROM
    } else if (mask & 0x80 != 0) {
        kind = .renamed_to; // IN_MOVED_TO
        if (is_dir) new_dir(w); // 挪进来的要补上；本来就看着的改了名，监视号照旧，换成新的路径
    } else if (mask & 0x400 != 0) {
        kind = .deleted; // IN_DELETE_SELF：监视的目录自己没了
    } else if (mask & 0x2 == 0) {
        return null; // 只认 IN_MODIFY 当修改
    }
    return kind;
}

// 刚报的 w.path 是个多出来的目录：补上监视（来不及的、没权限的不管）
fn new_dir(w: *Watcher) void {
    if (!w.recursive) return;
    const rel = mem.dupe(w.a, u8, w.path.items);
    defer mem.free(w.a, rel);
    add_dir(w, rel) catch {};
}

// Linux：给 root/rel 加监视（递归时连它下面的目录）
fn add_dir(w: *Watcher, rel: []const u8) !void {
    var full = List(u8).init(w.a);
    defer full.deinit();
    full.append_slice(w.root);
    if (rel.len > 0) {
        full.push('/');
        full.append_slice(rel);
    }
    const wd = try watch_add_path(w.handle, full.items);
    if (w.dirs.get(wd)) |old| mem.free(w.a, old); // 看着的目录改了名：监视号没变
    w.dirs.put(w.a, wd, mem.dupe(w.a, u8, rel));
    if (!w.recursive) return;
    const entries = try read_dir_path(w.a, full.items);
    defer free_dir(w.a, entries);
    for e in entries {
        if (!e.is_dir) continue;
        var sub = List(u8).init(w.a);
        defer sub.deinit();
        sub.append_slice(rel);
        if (rel.len > 0) sub.push('/');
        sub.append_slice(e.name);
        try add_dir(w, sub.items);
    }
}

// 本机字节序的 u32（inotify_event、FILE_NOTIFY_INFORMATION 都是本机的；地址不一定对齐）
fn read_u32(p: [*]const u8, off: usize) u32 {
    return mem.read(u32, p + off, mem.native);
}

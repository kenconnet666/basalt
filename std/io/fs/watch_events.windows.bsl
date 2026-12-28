// 文件监视按系统的部分（watch.bsl 的 Watcher 用）：Windows 的 ReadDirectoryChangesW 的事件（别的系统的在 watch_events.linux.bsl、watch_events.bsl）

import std.core.mem;

// 开始监视：目录的句柄已经打开（Io.watch_open），子目录由系统一起报。返回以后的变化一个不漏（不用等到第一次 next）
pub fn watch_start(w: *Watcher) !void {
    w.have = try os_watch_begin(
        w.handle, #ptr_from_int([*]u8, #int_from_ptr(w.buf.ptr))[0 .. w.buf.len * 8], w.recursive
    );
}

// 只有 macOS 要（FSEvents 的那一份）
pub fn watch_stop(w: *Watcher) void { _ = w; }

// 从 w.buf 里解析一个事件：路径放进 w.path，给出哪种变化；不报的给 null
pub fn watch_take(w: *Watcher) !?ChangeKind {
    const bytes = #ptr_from_int([*]u8, #int_from_ptr(w.buf.ptr));
    // FILE_NOTIFY_INFORMATION：下一个的偏移、动作、名字的字节数、UTF-16 的名字
    const p = bytes + w.at;
    const next_off = read_u32(p, 0);
    const action = read_u32(p, 4);
    const name_bytes = read_u32(p, 8);
    w.at = if (next_off == 0) w.have else w.at + (next_off as usize);
    const kind: ChangeKind = switch (action) {
        1 => .created,
        2 => .deleted,
        3 => .modified,
        4 => .renamed_from,
        5 => .renamed_to,
        else => return null, // 别的动作不报
    };
    try set_path_wide(w, p + 12, (name_bytes / 2) as usize);
    return kind;
}

// Windows：UTF-16 的相对路径（\ 分隔）→ UTF-8（/ 分隔）放进 path
fn set_path_wide(w: *Watcher, p: [*]const u8, units: usize) !void {
    w.path.clear();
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
        w.path.append_slice(w.a, enc[0..n]);
    }
}

// 本机字节序的 u32（inotify_event、FILE_NOTIFY_INFORMATION 都是本机的；地址不一定对齐）
fn read_u32(p: [*]const u8, off: usize) u32 {
    return mem.read(u32, p + off, mem.native);
}

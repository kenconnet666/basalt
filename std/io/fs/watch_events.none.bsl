// 没有系统的目标（网页里的 wasm、单片机；build.md 第 1 节的变体）：没有文件可监视

pub fn watch_start(w: *Watcher) !void {
    _ = w;
    return error.unsupported;
}

pub fn watch_stop(w: *Watcher) void {
    _ = w;
}

pub fn watch_take(w: *Watcher) !?ChangeKind {
    _ = w;
    return error.unsupported;
}

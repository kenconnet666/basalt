// 文件监视按系统的部分（watch.bsl 的 Watcher 用）：macOS 还没做（要接 FSEvents 或者 kqueue），报 unsupported
// （Windows 的在 watch_events.windows.bsl，Linux、安卓的 inotify 在 watch_events.posix.bsl）

pub fn watch_start(w: *Watcher) FsError!void {
    _ = w;
    return error.unsupported;
}

pub fn watch_take(w: *Watcher) FsError!?ChangeKind {
    _ = w;
    return error.unsupported;
}

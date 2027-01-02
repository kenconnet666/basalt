// #only: linux
// #release
// #output: dir stream ok
// 目录结束不能带出别的系统调用留下的 errno；读目录失败也不能当成正常结束。
import std.io;
import std.sys.posix;
import std.core.c;

extern fn dirfd(dir: *anyopaque) i32;
extern fn dup2(old: i32, new_fd: i32) i32;
extern fn close(fd: i32) i32;

pub fn main() void {
    const d = posix.dir_open(".");
    if (d == null) #panic("open directory");
    var flag: i32 = 0;
    var dots: usize = 0;
    while (true) {
        if (posix.touch_path("", null) == 0 or posix.errno() == 0) #panic("missing error");
        const name = posix.dir_next(d, &flag);
        if (name == null) break;
        const s = c.span(name);
        if (s == "." or s == "..") dots += 1;
    }
    if (posix.errno() != 0 or dots != 2) #panic("end of directory");

    // 用非目录替换刚打开的流的描述符，让首次读取稳定返回 ENOTDIR。
    const bad = posix.dir_open(".");
    if (bad == null) #panic("open second directory");
    const fd = posix.open("/dev/null", 0, 0);
    if (fd < 0) #panic("open null");
    if (dup2(fd, dirfd(bad)) < 0) #panic("dup2");
    if (posix.dir_next(bad, &flag) != null or posix.errno() != posix.enotdir) #panic("directory read error");
    io.println("dir stream ok");
    _ = close(fd);
    posix.dir_close(bad);
    posix.dir_close(d);
}

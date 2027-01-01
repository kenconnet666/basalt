// 同 c_system_windows，Linux 上的：struct stat 在 bits/struct_stat.h 里，那个文件还不许单独带
// #only: linux
// #output: 0 true true
// #output: Linux
import std.io;
import sys;

pub fn main() void {
    var s: sys.struct_stat = undefined;
    const got = sys.stat("/etc/passwd", &s);
    io.println($"{got} {s.st_mode & sys.S_IFMT == sys.S_IFREG} {sys.getpid() > 0}");
    var u: sys.struct_utsname = undefined;
    _ = sys.uname(&u);
    io.println($"{u.sysname[0..5]}");
}

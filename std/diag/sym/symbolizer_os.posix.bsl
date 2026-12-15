// 符号化的系统部分（symbolizer.bsl 用）：Linux、安卓（macOS 是 Mach-O、不走这条）。只用 libc，不靠 std.io

import std.core.mem;
import std.core.collections.{List};

const DlInfo = struct { addr: usize, name: [*]const u8 };

extern fn dl_iterate_phdr(cb: *fn (*DlInfo, usize, *usize) i32, data: *usize) i32;
extern fn open(path: [*:0]const u8, flags: i32, mode: u32) i32;
extern fn read(fd: i32, buf: [*]u8, n: usize) isize;
extern fn close(fd: i32) i32;
extern fn readlink(path: [*:0]const u8, buf: [*]u8, size: usize) isize;

fn first(info: *DlInfo, size: usize, data: *usize) i32 {
    _ = size;
    data.* = info.addr;
    return 1; // 第一项就是主程序
}

// 主程序的加载偏移（不是 PIE 的是 0）；和 Windows 的 os_main_base 一样是“地址减它得到文件里的地址”
pub fn os_main_base() ?u64 {
    var bias: usize = 0;
    if (dl_iterate_phdr(first, &bias) == 0) return null;
    return bias as u64;
}

fn read_fd(a: mem.Allocator, fd: i32) ?[]u8 {
    var out: List(u8) = .{};
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = read(fd, &buf, buf.len);
        if (n < 0) {
            out.deinit(a);
            return null;
        }
        if (n == 0) break;
        out.append_slice(a, buf[0 .. n as usize]) catch {
            out.deinit(a);
            return null;
        };
    }
    return out.to_owned_slice(a) catch null;
}

// 一个文件（路径以 0 结束）的全部字节
fn read_z(a: mem.Allocator, z: [*:0]const u8) ?[]u8 {
    const fd = open(z, 0, 0);
    if (fd < 0) return null;
    defer _ = close(fd);
    return read_fd(a, fd);
}

pub fn os_read_exe(a: mem.Allocator) ?[]u8 {
    var path: [4096]u8 = undefined;
    const n = readlink("/proc/self/exe", &path, path.len - 1);
    if (n <= 0) return null;
    path[n as usize] = 0;
    return read_z(a, &path);
}

pub fn os_read_file(a: mem.Allocator, path: []const u8) ?[]u8 {
    var z: [4096]u8 = undefined;
    if (path.len >= z.len) return null;
    for (path, 0..) |c, i| z[i] = c;
    z[path.len] = 0;
    return read_z(a, &z);
}

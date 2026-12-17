// 符号化的系统部分（symbolizer.bsl 用）：Linux、安卓（macOS 是 Mach-O、不走这条）。只用 libc，不靠 std.io

import std.core.mem;
import std.sys.posix;
import std.core.collections.{List};

// dl_iterate_phdr 的记录由加载器持有。回调只核对可执行段、复制路径和版本号，不在加载器锁内读文件。
const Phdr64 = struct { kind: u32, flags: u32, offset: u64, vaddr: u64, paddr: u64, filesz: u64, memsz: u64, alignment: u64 };
const Phdr32 = struct { kind: u32, offset: u32, vaddr: u32, paddr: u32, filesz: u32, memsz: u32, flags: u32, alignment: u32 };
const Phdr = if (#size_of(usize) == 8) Phdr64 else Phdr32;
const DlInfo = struct { addr: usize, name: ?[*]const u8, phdr: ?[*]const Phdr, count: u16, adds: u64, subs: u64 };
const ImageSearch = struct { pc: u64, buffer: []u8, result: ?Mapping = null };

extern fn dl_iterate_phdr(cb: *fn (*DlInfo, usize, *anyopaque) i32, data: *anyopaque) i32;
extern fn read(fd: i32, buf: [*]u8, n: usize) isize;
extern fn close(fd: i32) i32;
extern fn _NSGetExecutablePath(buf: [*]u8, size: *u32) i32;
extern fn _dyld_get_image_vmaddr_slide(index: u32) isize;
extern fn readlink(path: [*:0]const u8, buf: [*]u8, size: usize) isize;

fn first(info: *DlInfo, size: usize, data: *anyopaque) i32 {
    _ = size;
    const bias = data as *usize;
    bias.* = info.addr;
    return 1; // 第一项就是主程序
}

// 主程序的加载偏移（不是 PIE 的是 0）；和 Windows 的 os_main_base 一样是“地址减它得到文件里的地址”
pub fn os_main_base() ?u64 {
    if (posix.darwin) return #bit_cast(u64, _dyld_get_image_vmaddr_slide(0) as i64); // macOS：主映像（第 0 个）的 slide，运行时地址减它是链接时的地址
    var bias: usize = 0;
    if (dl_iterate_phdr(first, &bias) == 0) return null;
    return bias as u64;
}

fn locate(info: *DlInfo, size: usize, raw: *anyopaque) i32 {
    const search = raw as *ImageSearch;
    if (size < #offset_of(DlInfo, "count") + 2 or search.pc < info.addr) return 0;
    const name = info.name;
    if (name == null) return 0;
    if (name[0] == 0) return 0;
    const headers = info.phdr;
    if (headers == null) return 0;
    const relative = search.pc - info.addr;
    for *ph in headers[0..info.count] {
        if (ph.kind != 1 or ph.flags & 1 == 0) continue; // PT_LOAD 且 PF_X
        if (relative < ph.vaddr or relative - ph.vaddr >= ph.memsz) continue;
        var n: usize = 0;
        while (n < search.buffer.len and name[n] != 0) : (n += 1) search.buffer[n] = name[n];
        if (n == search.buffer.len) return 1;
        var mapped = Mapping{ .path = search.buffer[0..n], .bias = info.addr };
        if (size >= #offset_of(DlInfo, "subs") + 8) {
            mapped.adds = info.adds;
            mapped.subs = info.subs;
        }
        search.result = mapped;
        return 1;
    }
    return 0;
}

pub fn os_shared_image(pc: u64, buffer: []u8) ?Mapping {
    if (posix.darwin) {
        _ = pc;
        _ = buffer;
        return null;
    }
    var search = ImageSearch{ .pc, .buffer };
    _ = dl_iterate_phdr(locate, &search);
    return search.result;
}

// 整个文件读进来：能问出大小（普通文件）就一次分配好、直接读进去；问不出的（/proc 下的）按块追加。
// 以前一律按 64 KB 追加进 List，realloc + 拷贝是读调试信息那段的大头（Windows 上 VTune 量的 77% 的 CPU），Linux 上同样的写法
fn read_fd(a: mem.Allocator, fd: i32) ?[]u8 {
    const size = posix.lseek(fd, 0, 2); // SEEK_END
    if (size > 0 and size < (1 << 31)) {
        _ = posix.lseek(fd, 0, 0);
        const total = size as usize;
        const out = mem.alloc(a, u8, total) catch return null;
        var at: usize = 0;
        while (at < total) {
            const n = read(fd, out[at..].ptr, total - at);
            if (n <= 0) break;
            at += n as usize;
        }
        if (at == total) return out;
        mem.free(a, out);
        _ = posix.lseek(fd, 0, 0);
    } else if (size == 0) {
        _ = posix.lseek(fd, 0, 0);
    }
    var out: List(u8) = .{};
    const buf = mem.alloc(a, u8, 65536) catch return null; // 堆上：panic 可能发生在小栈的协程里
    while (true) {
        const n = read(fd, buf.ptr, 65536);
        if (n < 0) {
            out.deinit(a);
            mem.free(a, buf);
            return null;
        }
        if (n == 0) break;
        out.append_slice(a, buf[0 .. n as usize]) catch {
            out.deinit(a);
            mem.free(a, buf);
            return null;
        };
    }
    const outcome: ?[]u8 = out.to_owned_slice(a) catch null;
    mem.free(a, buf);
    return outcome;
}

// 一个文件（路径以 0 结束）的全部字节
fn read_z(a: mem.Allocator, z: [*:0]const u8) ?[]u8 {
    const fd = posix.open(z, 0, 0);
    if (fd < 0) return null;
    const exit_value: ?[]u8 = read_fd(a, fd);
    _ = close(fd);
    return exit_value;
}

pub fn os_read_exe(a: mem.Allocator) ?[]u8 {
    // 直接打开正在运行的映像。文件被原子替换或删除后，原路径可能已指向别的程序。
    return read_z(a, "/proc/self/exe");
}

pub fn os_read_file(a: mem.Allocator, path: []const u8) ?[]u8 {
    const z = mem.alloc(a, u8, path.len + 1) catch return null;
    for c, i in path, [0..) { z[i] = c; }
    z[path.len] = 0;
    const exit_value: ?[]u8 = read_z(a, z.ptr as [*:0]const u8);
    mem.free(a, z);
    return exit_value;
}

// 可执行文件的路径（UTF-8）：macOS 用 _NSGetExecutablePath；Linux 读 /proc/self/exe
pub fn os_exe_path(a: mem.Allocator) ?[]u8 {
    if (posix.darwin) {
        var size: u32 = 4096;
        const buf = mem.alloc(a, u8, 4096) catch return null;
        if (_NSGetExecutablePath(buf.ptr, &size) != 0) {
            mem.free(a, buf);
            return null;
        }
        var n: usize = 0;
        while (n < buf.len and buf[n] != 0) n += 1;
        const result = mem.dupe(a, u8, buf[0..n]) catch null;
        mem.free(a, buf);
        return result;
    }
    const path = mem.alloc(a, u8, 4096) catch return null;
    const n = readlink("/proc/self/exe", path.ptr, 4095);
    if (n <= 0) {
        mem.free(a, path);
        return null;
    }
    const copy = mem.dupe(a, u8, path[0 .. n as usize]) catch null;
    mem.free(a, path);
    return copy;
}

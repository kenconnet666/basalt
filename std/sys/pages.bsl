// 宿主的页映射和向下增长的栈。启动时单独加载，不能依赖完整堆或 std.sys 的其他模块。
import builtin;

const windows = builtin.os == .windows;
const darwin = builtin.os == .macos;
const linux = builtin.os == .linux or builtin.os == .android;
const mips = builtin.arch == "mips64el";
pub const glibc32 = if (#size_of(usize) == 4 and builtin.os == .linux) builtin.libc == "glibc" else false;

// 栈按通常的私有匿名映射分配，堆的大区还要求不预留交换空间（Darwin 没有该标志）。
const anonymous: i32 = if (darwin) 0x1002 else if (mips) 0x802 else 0x22;
pub const no_reserve: i32 = anonymous | (if (darwin) 0 else if (mips) 0x400 else 0x4000);

// MAP_FAILED 是全 1，不能拿 null 表示失败。
pub fn mmap(addr: ?*anyopaque, len: usize, prot: i32, flags: i32, fd: i32, off: i64) usize {
    return #int_from_ptr(bs_mmap(addr, len, prot, flags, fd, off) orelse return 0);
}

export fn bs_mmap(addr: ?*anyopaque, len: usize, prot: i32, flags: i32, fd: i32, off: i64) ?*anyopaque {
    if (darwin or linux) {
        if (glibc32) return mmap64(addr, len, prot, flags, fd, off);
        return native_mmap(addr, len, prot, flags, fd, off);
    }
    return #ptr_from_int(*anyopaque, ~(0 as usize));
}

pub fn munmap(addr: usize, len: usize) i32 {
    if (darwin or linux) return native_munmap(addr, len);
    return -1;
}

@link_name("munmap") extern fn native_munmap(addr: usize, len: usize) i32;
@link_name("mmap") extern fn native_mmap(addr: ?*anyopaque, len: usize, prot: i32, flags: i32, fd: i32, off: i64) ?*anyopaque;
extern fn mmap64(addr: ?*anyopaque, len: usize, prot: i32, flags: i32, fd: i32, off: i64) ?*anyopaque;
extern fn mprotect(addr: *anyopaque, len: usize, prot: i32) i32;
extern fn getpagesize() i32;

// Windows x64 / ARM64 的 SYSTEM_INFO。只读取 dwPageSize。
const SystemInfo = struct { cpu: u32, page_size: u32, rest: [5]u64 };
const reserve: u32 = 0x2000;
const commit: u32 = 0x1000;
const release: u32 = 0x8000;
const no_access: u32 = 1;
const read_write: u32 = 4;
extern fn GetSystemInfo(out: *SystemInfo) void;
extern fn VirtualAlloc(addr: ?*anyopaque, size: usize, kind: u32, protect: u32) ?*anyopaque;
extern fn VirtualFree(addr: *anyopaque, size: usize, kind: u32) i32;

var cached_page: usize = 0;

fn page_size() usize {
    const cached = #atomic_load(&cached_page, .relaxed);
    if (cached != 0) return cached;
    var n: usize = 0;
    if (windows) {
        var info: SystemInfo = undefined;
        GetSystemInfo(&info);
        n = info.page_size;
    } else if (darwin or linux) {
        const size = getpagesize();
        if (size <= 0) return 0;
        n = size as usize;
    }
    if (n != 0) #atomic_store(&cached_page, n, .relaxed);
    return n;
}

pub const reserve_stack = bs_stack_alloc;
pub const release_stack = bs_stack_free;

// 只在保护页就绪后写回可用长度。页取整、加保护页和地址计算都必须能表示。
export fn bs_stack_alloc(size: *usize) ?[*]u8 {
    const page = page_size();
    if (page == 0 or size.* == 0) return null;
    const rounded = #checked_add(size.*, page - 1) orelse return null;
    const usable = rounded / page * page;
    const total = #checked_add(usable, page) orelse return null;
    if (total > (~(0 as usize) >> 1)) return null;
    var lo: [*]u8 = undefined;
    if (windows) {
        // 先保留整段地址，再只提交可用页。最低的一页保持不可访问。
        const base = VirtualAlloc(null, total, reserve, no_access) orelse return null;
        lo = (base as [*]u8) + page;
        if (VirtualAlloc(lo as *anyopaque, usable, commit, read_write) == null) {
            _ = VirtualFree(base, 0, release);
            return null;
        }
    } else if (darwin or linux) {
        const base = mmap(null, total, 3, anonymous, -1, 0);
        if (base == ~(0 as usize)) return null;
        if (base == 0 or mprotect(#ptr_from_int(*anyopaque, base), page, 0) != 0) {
            _ = munmap(base, total);
            return null;
        }
        lo = #ptr_from_int([*]u8, base + page);
    } else return null;
    size.* = usable;
    return lo;
}

export fn bs_stack_free(lo: [*]u8, size: usize) void {
    const page = page_size();
    if (page == 0) return;
    const base = #checked_sub(#int_from_ptr(lo), page) orelse return;
    if (windows) {
        _ = VirtualFree(#ptr_from_int(*anyopaque, base), 0, release);
    } else if (darwin or linux) {
        const total = #checked_add(size, page) orelse return;
        _ = munmap(base, total);
    }
}

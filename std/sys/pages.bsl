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

// 同一线程只缓存一种页数的向下增长栈。链表放在已经用过的栈顶，不触碰下方的新页或保护页。
// Debug 和消毒器仍直接归还映射，便于及时发现释放后访问。未登记的外部线程没有清理点，不缓存。
const reuse = builtin.mode == .release and builtin.sanitize == .none;
const max_cache_bytes = 12 * 1024 * 1024;
const max_cached_stacks = 256;
const max_stack_bytes = 512 * 1024;
const idle_stack_bytes = 128 * 1024;
const Link = struct { next: ?[*]u8 };
const StackCache = struct {
    enabled: bool = false,
    live: usize = 0,
    size: usize = 0,
    count: usize = 0,
    head: ?[*]u8 = null,

    fn link(lo: [*]u8, size: usize) *Link {
        return #ptr_from_int(*Link, #int_from_ptr(lo) + size - #size_of(Link));
    }

    fn pop(self: *StackCache) [*]u8 {
        const lo = self.head.!;
        self.head = StackCache.link(lo, self.size).next;
        self.count -= 1;
        return lo;
    }

    fn trim(self: *StackCache) void {
        while (self.head != null) release_stack(self.pop(), self.size);
    }

    fn put(self: *StackCache, lo: [*]u8, size: usize, page: usize) bool {
        if (self.live == 0) return false;
        self.live -= 1;
        // 退出最后一个协程（含事件循环的主栈）时只留一块小栈给连续的 spawn。
        if (self.live == 0) self.trim();
        if (page == 0 or size == 0 or size > max_stack_bytes or size % page != 0) return false;
        if (self.live == 0 and size > idle_stack_bytes) return false;
        if (self.count >= max_cached_stacks or (self.count + 1) * (size + page) > max_cache_bytes) return false;
        if (self.count != 0 and self.size != size) return false;
        self.size = size;
        StackCache.link(lo, size).next = self.head;
        self.head = lo;
        self.count += 1;
        return true;
    }
};

threadlocal var stacks: StackCache = .{};

pub fn stack_thread_init() void {
    if (reuse) stacks.enabled = true;
}

pub fn stack_thread_exit() void {
    if (!reuse) return;
    stacks.trim();
    stacks = .{};
}

// 信号备用栈有独立的注册和撤销过程，直接向系统申请，不参与协程栈复用。
pub fn reserve_stack(size: *usize) ?[*]u8 {
    return allocate_stack(size, false);
}

export fn bs_stack_alloc(size: *usize) ?[*]u8 {
    return allocate_stack(size, reuse and stacks.enabled);
}

export fn bs_stack_free(lo: [*]u8, size: usize) void {
    if (reuse and stacks.enabled and stacks.put(lo, size, page_size())) return;
    release_stack(lo, size);
}

// 只在保护页就绪后写回可用长度。页取整、加保护页和地址计算都必须能表示。
fn allocate_stack(size: *usize, cached: bool) ?[*]u8 {
    const page = page_size();
    if (page == 0 or size.* == 0) return null;
    const rounded = #checked_add(size.*, page - 1);
    if (rounded == null) return null;
    const usable = rounded / page * page;
    const total = #checked_add(usable, page);
    if (total == null) return null;
    if (total > (~(0 as usize) >> 1)) return null;
    if (cached and stacks.head != null and stacks.size == usable) {
        size.* = usable;
        stacks.live += 1;
        return stacks.pop();
    }
    var lo: [*]u8 = undefined;
    if (windows) {
        // 先保留整段地址，再只提交可用页。最低的一页保持不可访问。
        const base = VirtualAlloc(null, total, reserve, no_access);
        if (base == null) return null;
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
    if (cached) stacks.live += 1;
    size.* = usable;
    return lo;
}

pub fn release_stack(lo: [*]u8, size: usize) void {
    const page = page_size();
    if (page == 0) return;
    const base = #checked_sub(#int_from_ptr(lo), page);
    if (base == null) return;
    if (windows) {
        _ = VirtualFree(#ptr_from_int(*anyopaque, base), 0, release);
    } else if (darwin or linux) {
        const total = #checked_add(size, page);
        if (total == null) return;
        _ = munmap(base, total);
    }
}

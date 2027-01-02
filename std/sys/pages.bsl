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
    return #int_from_ptr(bs_mmap(addr, len, prot, flags, fd, off) ?? return 0);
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
@link_name("mmap") extern fn native_mmap(
    addr: ?*anyopaque, len: usize, prot: i32, flags: i32, fd: i32, off: i64
) ?*anyopaque;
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

/// 一页多少字节（4096，Apple 芯片上 16384）
pub fn page_size() usize {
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

// ---------------------------------------------------------------- 有栈协程的栈

// 一块栈（同 basalt_rt.h 的 BsStack、std.core.co 里的那份）：能用的是 [lo, lo + size)，再往下是保护页。
// Windows 上 [limit, lo + size) 已经提交，base 是保留的起点（TEB 的 DeallocationStack），guarantee 是栈溢出时留给处理的字节
// （TEB 的 GuaranteedStackBytes）；别的系统整段映射（物理页用到才给），limit = lo、guarantee = 0
pub const Stack = struct { lo: [*]u8, size: usize, limit: [*]u8, base: [*]u8, guarantee: usize };

// Windows 按需提交（同系统的线程栈、CreateFiberEx；参考 corosensei 的 stack/windows.rs）。从下往上：只保留不提交的一页（硬保护页）、
// 留给软保护区往下挪的地方、能用的栈。一开始只提交最上面 top 那么多，紧挨着下面是软保护区（两页加保证量，都是 PAGE_GUARD）：
// 栈用到它时内核把碰到的页变成普通的页、在下面再提交新的、改 TEB 的 StackLimit（切换时 TEB 的这几项跟着协程走）；挪不下去时报栈溢出，
// 软保护区变成普通的页留给处理（崩溃过滤器要在原线程上建报告线程）。协程的保证量比线程的（64 KB）小：每个协程都要提交它
const guard_pages: usize = 2; // 64 位上出错的地址可能在保护页里 8 KB 以内（同 corosensei）
const fiber_guarantee: usize = 16 * 1024;
const page_guard: u32 = 0x100;

// 同一线程缓存还回来的栈，按大小分几格（事件版的 1 MB、co.spawn 默认的 56 KB 各自复用）。链表放在用过的栈顶上，不碰下面的新页和保护页；
// Windows 上还记着它提交到哪（再拿出来时 TEB 的 StackLimit 照它）。Debug 和消毒器直接还给系统，便于及时发现释放后访问；
// 没登记的外部线程没有清理的时候，不缓存。
const reuse = builtin.mode == .release and builtin.sanitize == .none;
const max_cache_bytes = 12 * 1024 * 1024;
const max_cached_stacks = 256;
const max_stack_bytes = 2 * 1024 * 1024;
const idle_stack_bytes = 128 * 1024;
const guessed_bytes = 64 * 1024; // 看不出用到哪的系统上，一块大的当占着这么多
const size_classes = 4;
const Link = struct { next: ?[*]u8, limit: [*]u8 };
const Bucket = struct { size: usize, count: usize, head: ?[*]u8 };

const StackCache = struct {
    enabled: bool = false,
    live: usize = 0, // 这个线程要走、还没还的
    count: usize = 0,
    bytes: usize = 0,
    buckets: [size_classes]Bucket = #zero([size_classes]Bucket),

    // 真占着多少内存：Windows 记着提交到哪；别的系统用到的页才占，看不出来，照小的估
    fn held(s: *const Stack) usize {
        return if (windows) #int_from_ptr(s.lo) + s.size - #int_from_ptr(s.limit) else #min(s.size, guessed_bytes);
    }

    fn link(lo: [*]u8, size: usize) *Link {
        return #ptr_from_int(*Link, #int_from_ptr(lo) + size - #size_of(Link));
    }

    // 那一格里拿一块：最上面提交的够 first 才用（Windows；别的系统整段都能写）
    fn take(self: *StackCache, size: usize, first: usize) ?Stack {
        for *b in &self.buckets {
            if (b.size != size or b.head == null) continue;
            const lo = b.head;
            const l = StackCache.link(lo, size);
            if (#int_from_ptr(lo) + size - #int_from_ptr(l.limit) < first) return null;
            b.head = l.next;
            b.count -= 1;
            self.count -= 1;
            self.live += 1;
            const s = describe(lo, size, l.limit);
            self.bytes -= StackCache.held(&s);
            return s;
        }
        return null;
    }

    fn trim(self: *StackCache) void {
        for *b in &self.buckets {
            while (b.head) |lo| {
                const l = StackCache.link(lo, b.size);
                b.head = l.next;
                const s = describe(lo, b.size, l.limit);
                unmap_stack(&s);
            }
            b.* = #zero(Bucket);
        }
        self.count = 0;
        self.bytes = 0;
    }

    fn put(self: *StackCache, s: *const Stack) bool {
        if (self.live == 0) return false;
        self.live -= 1;
        // 退出最后一个协程（含事件循环的主栈）时只留一块小栈给接着的 spawn
        if (self.live == 0) self.trim();
        if (s.size > max_stack_bytes) return false;
        if (self.live == 0 and s.size > idle_stack_bytes) return false;
        const held = StackCache.held(s);
        if (self.count >= max_cached_stacks or self.bytes + held > max_cache_bytes) return false;
        var slot: ?*Bucket = null;
        for *b in &self.buckets {
            if (b.size == s.size) {
                slot = b;
                break;
            }
            if (slot == null and b.count == 0) slot = b; // 空着的格子：换成这个大小
        }
        const b = slot ?? return false;
        b.size = s.size;
        StackCache.link(s.lo, s.size).* = .{ .next = b.head, .limit = s.limit };
        b.head = s.lo;
        b.count += 1;
        self.count += 1;
        self.bytes += held;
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

// 能用 size 字节、最上面 top 字节先能写的一块栈（取整到页）；要不到给 false，out 不动
export fn bs_stack_alloc(out: *Stack, size: usize, top: usize) bool {
    const page = page_size();
    if (page == 0 or size == 0) return false;
    const usable = round_up(size, page) ?? return false;
    const first = round_up(#max(top, 1), page) ?? return false;
    if (first > usable) return false;
    const cached = reuse and stacks.enabled;
    if (cached) {
        if (stacks.take(usable, first)) |s| {
            out.* = s;
            return true;
        }
    }
    out.* = map_stack(usable, first) ?? return false;
    if (cached) stacks.live += 1;
    return true;
}

export fn bs_stack_free(s: *const Stack) void {
    if (reuse and stacks.enabled and stacks.put(s)) return;
    unmap_stack(s);
}

fn round_up(n: usize, page: usize) ?usize {
    const r = #checked_add(n, page - 1) ?? return null;
    return r / page * page;
}

// 软保护区加硬保护页（Windows），别的系统只有一页硬保护页
fn below(page: usize) usize {
    if (windows) return guard_pages * page + (round_up(fiber_guarantee, page) ?? 0) + page;
    return page;
}

// 缓存里的一块：lo、大小、提交到哪就定了别的几项
fn describe(lo: [*]u8, size: usize, limit: [*]u8) Stack {
    const base = #ptr_from_int([*]u8, #int_from_ptr(lo) - below(page_size()));
    return .{ .lo, .size, .limit, .base, .guarantee = if (windows) fiber_guarantee else 0 };
}

// 新映射一块：能用 usable 字节（页的倍数），Windows 上先提交最上面 first 字节
fn map_stack(usable: usize, first: usize) ?Stack {
    const page = page_size();
    const extra = below(page);
    const total = #checked_add(usable, extra) ?? return null;
    if (total > (~(0 as usize) >> 1)) return null;
    if (windows) {
        const base = VirtualAlloc(null, total, reserve, no_access) ?? return null;
        const lo = (base as [*]u8) + extra;
        const limit = lo + (usable - first);
        const guard = extra - page;
        if (VirtualAlloc(limit as *anyopaque, first, commit, read_write) == null or
                VirtualAlloc(
                    #ptr_from_int(*anyopaque, #int_from_ptr(limit) - guard), guard, commit, read_write | page_guard
                ) == null) {
            _ = VirtualFree(base, 0, release);
            return null;
        }
        return .{ .lo, .size = usable, .limit, .base = base as [*]u8, .guarantee = fiber_guarantee };
    }
    const lo = map_posix(usable, page) ?? return null;
    return describe(lo, usable, lo);
}

fn unmap_stack(s: *const Stack) void {
    if (windows) {
        _ = VirtualFree(s.base as *anyopaque, 0, release);
    } else {
        release_stack(s.lo, s.size);
    }
}

// 整段映射、最下面一页不可访问；给能用的最低地址
fn map_posix(usable: usize, page: usize) ?[*]u8 {
    if (!(darwin or linux)) return null;
    const total = #checked_add(usable, page) ?? return null;
    const base = mmap(null, total, 3, anonymous, -1, 0);
    if (base == ~(0 as usize)) return null;
    if (base == 0 or mprotect(#ptr_from_int(*anyopaque, base), page, 0) != 0) {
        _ = munmap(base, total);
        return null;
    }
    return #ptr_from_int([*]u8, base + page);
}

// 信号的备用栈（POSIX）：有独立的登记和撤销，直接向系统要，不参与协程栈的复用。size 取整到页后写回
pub fn reserve_stack(size: *usize) ?[*]u8 {
    const page = page_size();
    if (page == 0 or size.* == 0) return null;
    const usable = round_up(size.*, page) ?? return null;
    if (usable > (~(0 as usize) >> 2)) return null;
    const lo = map_posix(usable, page) ?? return null;
    size.* = usable;
    return lo;
}

pub fn release_stack(lo: [*]u8, size: usize) void {
    const page = page_size();
    if (page == 0 or !(darwin or linux)) return;
    const base = #checked_sub(#int_from_ptr(lo), page) ?? return;
    const total = #checked_add(size, page) ?? return;
    _ = munmap(base, total);
}

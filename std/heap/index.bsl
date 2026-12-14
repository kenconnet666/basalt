//*
通用分配器 Gpa（std.md 第 5 节，自己写，参考 mimalloc v3）：线程安全、按大小分档、每个线程自己的堆。

    const a = mem.gpa();
    const xs = try mem.alloc(a, u32, 100);
    defer mem.free(a, xs);

三层：
- 区：一次向系统要一大段地址（256 MB，只保留、不提交），切成 64 KB 的页，位图记哪页分出去了、哪页提交着；全局一把自旋锁
  （只有拿页、还页时进锁，64 KB 一次）。区的第一页放区自己的记录。还回来的页先留着提交的（下次拿不用再缺页），
  留够 4 MB 以后再还回来的就把物理内存还给系统（Windows 上 MEM_DECOMMIT、Linux 上 MADV_DONTNEED；地址留着）。
- 页：页头在页的开头，后面是一样大的块；页按 64 KB 对齐，块所在的页就是地址往下取整，不用块头。
  同一个线程分配、放回不用锁（页里的空闲链表）；别的线程放回的挂在那页的 thread_free 上（无锁的栈），页的主人自己的空闲块用完时一次收回来。
  分配时能给块的页挪到这档的链表头；一页的块全放回了、又不是链表头（最近分配用的那页留着，免得来回拿还），这页还给区。
- 堆：每个线程一个（第一次分配时建），每档一串页。线程退出时（std.core.thread 起的线程、经钩子登记的 C 线程会调 gpa_thread_exit）
  全空的页还给区，还有块在外面的页放弃：挂到全局的“没主的页”上，别的线程那档缺页时先收养；没主的时候别的线程放回的块照样挂在 thread_free 上。

32 档：16..128 每 16 一档，往上每翻一倍分四档，到 8 KB；更大的、对齐要求超过 16 的直接找系统（接口的 free 带着大小，分得清走的哪条路）。
debug 档的检查（都 panic）：放回的指针不是块的开头、放回时给的大小和分配时不在一档、放了两次、放回以后又写过（放回时填 0xDD，再分出去时查）。
开了消毒器（--sanitize）时全都找系统（消毒器拦 malloc 这一族，看得见每块的边界）。
边界：没主的页一直没人要这一档时一直留着（mimalloc 也是）；主线程退出不交页（进程跟着结束）；没登记的 C 线程退出时它的页留着没主。
*//

import builtin;
import std.sys.posix;
import std.core.prof;
import std.core.mem.{Allocator};

extern fn bs_sys_alloc(size: usize, align: usize) ?[*]u8; // 运行时的系统分配（按 align 对齐）
extern fn bs_sys_free(p: [*]u8, size: usize, align: usize) void;

const page_size: usize = 64 * 1024;
const small_max: usize = 8192; // 再大的直接找系统
const classes: usize = 32;
const header: usize = 128; // 页头占的地方（块从这里开始）
const arena_size: usize = 256 * 1024 * 1024;
const arena_words: usize = arena_size / page_size / 64; // 位图的字数
const keep_committed: usize = 64; // 还回来的页最多留这么多提交着的（4 MB），再多的把物理内存还给系统
const freed_byte: u8 = 0xDD; // debug 档放回的块填的
const check_key: usize = #trunc(usize, 0x5EED_F2EE_B10C_CAFE); // debug 档放回的块第二个字写 地址 ^ 它（再放一次就认得出）

// ---------------------------------------------------------------- 区（一大段地址，切成页）

const Arena = struct {
    base: usize, // 第 0 页的地址（64 KB 对齐；第 0 页放这个记录）
    used: [arena_words]u64, // 分出去的页
    committed: [arena_words]u64, // 提交着的页（没分出去、提交着的是留着下次用的）
    next: ?*Arena,
};

var arenas: ?*Arena = null;
var arena_lock: u32 = 0;
var reserved: usize = 0; // 向系统保留的地址
var pages_used: usize = 0; // 分出去的页（在哪个线程的堆里，或者没主）
var free_committed: usize = 0; // 没分出去、还提交着的页

fn lock() void {
    while (#atomic_rmw(&arena_lock, .xchg, 1, .acquire) != 0) {
        while (#atomic_load(&arena_lock, .relaxed) != 0) yield_cpu();
    }
}

fn unlock() void {
    #atomic_store(&arena_lock, 0, .release);
}

fn yield_cpu() void {
    if (builtin.os == .windows) {
        _ = SwitchToThread();
    } else {
        _ = sched_yield();
    }
}

// 向系统要一个区（拿着锁调）：Windows 上保留的地址按 64 KB 对齐，Linux 上多要一页再往上取整
fn new_arena() ?*Arena {
    var base: usize = 0;
    if (builtin.os == .windows) {
        const p = VirtualAlloc(null, arena_size, mem_reserve, page_noaccess) orelse return null;
        base = #int_from_ptr(p);
        if (VirtualAlloc(p, #size_of(Arena), mem_commit, page_readwrite) == null) return null;
    } else {
        const p = mmap(null, arena_size + page_size, 3, posix.map_private_anon, -1, 0); // 读写、私有匿名（标志按系统，posix.bsl）
        if (p == ~(0 as usize)) return null;
        base = (p + page_size - 1) & ~(page_size - 1);
    }
    const ar = #ptr_from_int(*Arena, base);
    ar.* = .{ .base, .used = #zero([arena_words]u64), .committed = #zero([arena_words]u64), .next = arenas };
    ar.used[0] = 1; // 第 0 页是这个记录
    ar.committed[0] = 1;
    arenas = ar;
    reserved += arena_size;
    return ar;
}

// 在 ar 里找一页没分出去的（committed_only：只要提交着的）；找到就标上、该提交的提交（拿着锁调）
fn find_page(ar: *Arena, committed_only: bool) ?*Page {
    for (0..arena_words) |i| {
        var cand = ~ar.used[i];
        if (committed_only) cand &= ar.committed[i];
        if (cand == 0) continue;
        return claim_page(ar, i * 64 + (#ctz(cand) as usize));
    }
    return null;
}

// 把 ar 的第 idx 页标成分出去的（没提交的先提交）；拿着锁调
fn claim_page(ar: *Arena, idx: usize) ?*Page {
    const i = idx / 64;
    const mask = (1 as u64) << (idx % 64);
    const addr = ar.base + idx * page_size;
    if (ar.committed[i] & mask == 0) {
        if (!commit(addr)) return null;
        ar.committed[i] |= mask;
    } else {
        free_committed -= 1;
    }
    ar.used[i] |= mask;
    pages_used += 1;
    const pg = #ptr_from_int(*Page, addr);
    pg.arena = ar;
    return pg;
}

// 拿一页：先找留着的（提交着的），再找没提交的，都没有再要一个区
fn page_acquire() ?*Page {
    lock();
    defer unlock();
    var pass: u32 = if (free_committed > 0) 0 else 1;
    while (pass < 2) : (pass += 1) {
        var it = arenas;
        while (it) |ar| {
            if (find_page(ar, pass == 0)) |pg| return pg;
            it = ar.next;
        }
    }
    const ar = new_arena() orelse return null;
    return claim_page(ar, 1); // 新区：第 0 页是区的记录，第 1 页空着
}

// 还一页：留够了就把物理内存还给系统
fn page_release(pg: *Page) void {
    #atomic_store(&pg.heap, null, .relaxed);
    const ar = pg.arena;
    const idx = (#int_from_ptr(pg) - ar.base) / page_size;
    const i = idx / 64;
    const mask = (1 as u64) << (idx % 64);
    lock();
    defer unlock();
    ar.used[i] &= ~mask;
    pages_used -= 1;
    if (free_committed < keep_committed) {
        free_committed += 1;
    } else {
        decommit(#int_from_ptr(pg));
        ar.committed[i] &= ~mask;
    }
}

fn commit(addr: usize) bool {
    if (builtin.os == .windows) {
        return VirtualAlloc(#ptr_from_int(*anyopaque, addr), page_size, mem_commit, page_readwrite) != null;
    } else {
        return true; // Linux：映射时就能读写，碰到才占物理内存
    }
}

fn decommit(addr: usize) void {
    if (builtin.os == .windows) {
        _ = VirtualFree(#ptr_from_int(*anyopaque, addr), page_size, mem_decommit);
    } else {
        _ = madvise(#ptr_from_int(*anyopaque, addr), page_size, 4); // MADV_DONTNEED：物理内存还掉，再碰是全 0 的
    }
}

// ---------------------------------------------------------------- 页和堆

// 空闲块（放在块自己里）；check 只有 debug 档用
const FreeBlock = struct { next: ?*FreeBlock, check: usize };

// 页头（在页的开头），后面是一样大的块
const Page = struct {
    free: ?*FreeBlock, // 本线程放回的、可以直接用的
    thread_free: ?*FreeBlock, // 别的线程放回的（原子地推）
    heap: ?*Heap, // 哪个线程的（没主、还回区里的是 null；原子地读写：只有主人自己会读到自己）
    next: ?*Page, // 同一档的前后页（堆里的，或者没主的那串）
    prev: ?*Page,
    arena: *Arena,
    block_size: usize,
    bump: usize, // 还没切出去过的第一块（从页的开头算）
    used: usize, // 切出去、还没放回的块数（别的线程放回、还没收回来的也算在里面）
    class: usize,
};

const Heap = struct {
    pages: [classes]?*Page, // 每档的页，能给块的在前面
};

threadlocal var local_heap: ?*Heap = null;

// 没主的页（线程退出时放弃的），按档；拿着 arena_lock 动
var abandoned: [classes]?*Page = #zero([classes]?*Page);
var abandoned_count: usize = 0; // 不拿锁先看一眼用（原子地读写）

// 档 → 块的大小
fn class_size(c: usize) usize {
    if (c < 8) return (c + 1) * 16;
    const p = 7 + (c - 8) / 4;
    return (5 + (c - 8) % 4) << (p - 2);
}

// 大小 → 档（size 在 1..small_max）
fn class_of(size: usize) usize {
    if (size <= 128) return (size + 15) / 16 - 1;
    const p = 63 - (#clz((size - 1) as u64) as usize); // size - 1 的最高位
    const step = (1 as usize) << (p - 2);
    return 8 + (p - 7) * 4 + ((size - 1) / step + 1 - 5);
}

fn heap() ?*Heap {
    if (local_heap) |h| return h;
    const raw = bs_sys_alloc(#size_of(Heap), 64) orelse return null;
    const h = raw as *Heap;
    h.pages = #zero([classes]?*Page);
    local_heap = h;
    return h;
}

fn page_of(p: [*]u8) *Page {
    return #ptr_from_int(*Page, #int_from_ptr(p) & ~(page_size - 1));
}

fn push_page(list: *?*Page, pg: *Page) void {
    pg.prev = null;
    pg.next = list.*;
    if (list.*) |first| first.prev = pg;
    list.* = pg;
}

fn unlink_page(list: *?*Page, pg: *Page) void {
    if (pg.prev) |p| p.next = pg.next else list.* = pg.next;
    if (pg.next) |n| n.prev = pg.prev;
    pg.next = null;
    pg.prev = null;
}

fn new_page(h: *Heap, c: usize) ?*Page {
    const pg = page_acquire() orelse return null;
    pg.free = null;
    pg.thread_free = null;
    #atomic_store(&pg.heap, h, .relaxed);
    pg.block_size = class_size(c);
    pg.bump = header;
    pg.used = 0;
    pg.class = c;
    push_page(&h.pages[c], pg);
    return pg;
}

// 收养一页这一档没主的页（别的线程退出时放弃的）：主人换成 h，别的线程放回的块等 take 收
fn adopt(h: *Heap, c: usize) ?*Page {
    if (#atomic_load(&abandoned_count, .relaxed) == 0) return null;
    lock();
    const got = abandoned[c];
    if (got) |pg| {
        unlink_page(&abandoned[c], pg);
        #atomic_store(&abandoned_count, abandoned_count - 1, .relaxed);
    }
    unlock();
    const pg = got orelse return null;
    #atomic_store(&pg.heap, h, .relaxed);
    push_page(&h.pages[c], pg);
    return pg;
}

// 别的线程放回的收回来：每块都算本线程放回的
fn collect(pg: *Page) void {
    if (#atomic_load(&pg.thread_free, .relaxed) == null) return;
    var it = #atomic_rmw(&pg.thread_free, .xchg, null, .acquire);
    while (it) |b| {
        it = b.next;
        b.next = pg.free;
        pg.free = b;
        pg.used -= 1;
    }
}

// 从一页里拿一块：自己的空闲链表、没切过的、别的线程放回的
fn take(pg: *Page) ?[*]u8 {
    if (pg.free == null and pg.bump + pg.block_size > page_size) collect(pg);
    if (pg.free) |b| {
        pg.free = b.next;
        pg.used += 1;
        if (builtin.mode == .debug) check_reuse(pg, b);
        return b as [*]u8;
    }
    if (pg.bump + pg.block_size <= page_size) {
        const at = #ptr_from_int([*]u8, #int_from_ptr(pg) + pg.bump);
        pg.bump += pg.block_size;
        pg.used += 1;
        if (builtin.mode == .debug) (at as *FreeBlock).check = 0; // 页可能是别的档还回来的：旧块留下的 check 可能正好对上
        return at;
    }
    return null;
}

fn alloc_small(size: usize) ?[*]u8 {
    const h = heap() orelse return null;
    const c = class_of(size);
    var it = h.pages[c];
    while (it) |pg| {
        if (take(pg)) |b| {
            if (pg.prev != null) { // 挪到链表头：下次先找它，满了的慢慢沉到后面
                unlink_page(&h.pages[c], pg);
                push_page(&h.pages[c], pg);
            }
            return b;
        }
        it = pg.next;
    }
    return alloc_from_new_page(h, c);
}

// 这档的页都满了（少走的那条路，不内联进分配的快路径）。
// 收养没主的页：放弃时块可能全在外面（整页是满的），拿不到就接着收养、都没有再要新页（收养来的留在这档的链表里，块放回来以后照常用）。
@cold
@inline(.never)
fn alloc_from_new_page(h: *Heap, c: usize) ?[*]u8 {
    // 2026-12-13 以前收养到一页就不要新页了：满的页拿不到块，当成没内存（用例运行器里线程进出多时的 out_of_memory）
    while (adopt(h, c)) |pg| {
        if (take(pg)) |b| return b;
    }
    const pg = new_page(h, c) orelse return null;
    return take(pg);
}

fn free_small(p: [*]u8, size: usize) void {
    const pg = page_of(p);
    const b = p as *FreeBlock;
    if (builtin.mode == .debug) check_free(pg, p, size);
    if (local_heap) |h| {
        if (#atomic_load(&pg.heap, .relaxed) == local_heap) { // 自己的：直接放回（没主的页是 null，这里 local_heap 不是）
            b.next = pg.free;
            pg.free = b;
            pg.used -= 1;
            if (pg.used == 0 and pg.prev != null) { // 全空了、不是最近分配用的那页：还给区
                unlink_page(&h.pages[pg.class], pg);
                page_release(pg);
            }
            return;
        }
    }
    var head = #atomic_load(&pg.thread_free, .relaxed); // 别的线程的（或者没主的）：推到那页的 thread_free 上
    while (true) {
        b.next = head;
        if (#atomic_cmpxchg_weak(&pg.thread_free, head, b, .release, .relaxed)) |now| {
            head = now;
        } else {
            return;
        }
    }
}

// debug 档：放回的是不是这页分出去的块、大小对不对、是不是放第二次；查过的块填上 freed_byte、记下 check
fn check_free(pg: *Page, p: [*]u8, size: usize) void {
    const off = #int_from_ptr(p) - #int_from_ptr(pg);
    if (off < header or (off - header) % pg.block_size != 0) #panic("Gpa: freeing a pointer that isn't the start of a block it handed out");
    if (class_size(class_of(size)) != pg.block_size) #panic("Gpa: freeing with a size from another size class than the allocation (the size passed to free must be the allocated one)");
    const b = p as *FreeBlock;
    if (b.check == #int_from_ptr(p) ^ check_key) #panic("Gpa: block freed twice");
    b.check = #int_from_ptr(p) ^ check_key;
    for (p[#size_of(FreeBlock)..pg.block_size]) |*x| x.* = freed_byte;
}

// debug 档：从空闲链表再分出去的块，放回以后没人写过
fn check_reuse(pg: *Page, b: *FreeBlock) void {
    const bytes = b as [*]u8;
    for (bytes[#size_of(FreeBlock)..pg.block_size]) |x| if (x != freed_byte) #panic("Gpa: a block was written after it was freed (use after free)");
    b.check = 0;
}

// 开了消毒器（--sanitize）时一律找系统：自己切的页里的越界、用已经放掉的，消毒器看不见
fn small(size: usize, align: usize) bool {
    return size <= small_max and align <= 16 and builtin.sanitize == .none;
}

// ---------------------------------------------------------------- 接口

// 通用分配器：用 mem.gpa() 拿接口值（全局一个，线程安全）
pub const Gpa = struct {
    pub fn alloc(self: *Gpa, size: usize, align: usize) ?[*]u8 {
        _ = self;
        const p = if (small(size, align)) alloc_small(size) else bs_sys_alloc(size, align);
        if (builtin.profile) { // --profile：分配报给 Tracy
            if (p) |q| prof.alloc(q, size);
        }
        return p;
    }

    pub fn resize(self: *Gpa, p: [*]u8, old: usize, new: usize, align: usize) bool {
        _ = self;
        _ = p;
        if (small(old, align)) return small(new, align) and class_of(new) == class_of(old); // 同一档：原地就行
        return new <= old;
    }

    pub fn free(self: *Gpa, p: [*]u8, size: usize, align: usize) void {
        _ = self;
        if (builtin.profile) prof.free(p);
        if (small(size, align)) free_small(p, size) else bs_sys_free(p, size, align);
    }
};

var gpa_state: Gpa = .{};

// 通用分配器（线程安全、每个线程自己的堆）
pub fn gpa() Allocator {
    return &gpa_state as Allocator;
}

//*
线程要退出时调：全空的页还给区，还有块在外面的页放弃（别的线程缺这一档的页时收养）。
std.core.thread 起的线程、经钩子 bs_thread_leave 的 C 线程自己会调；之后这个线程再分配会建新的堆
*//
pub fn gpa_thread_exit() void {
    const h = local_heap orelse return;
    local_heap = null;
    for (0..classes) |c| {
        var it = h.pages[c];
        while (it) |pg| {
            it = pg.next;
            collect(pg);
            if (pg.used == 0) {
                page_release(pg);
                continue;
            }
            #atomic_store(&pg.heap, null, .relaxed);
            lock();
            push_page(&abandoned[c], pg);
            #atomic_store(&abandoned_count, abandoned_count + 1, .relaxed);
            unlock();
        }
    }
    bs_sys_free(h as [*]u8, #size_of(Heap), 64);
}

// 通用分配器现在的样子（gpa_stats 给的）
pub const GpaStats = struct {
    reserved: usize, // 向系统保留的地址（字节）
    pages_used: usize, // 分出去的 64 KB 页（在线程的堆里，或者没主）
    pages_cached: usize, // 还回来、还提交着留着下次用的页
    pages_abandoned: usize, // 没主的页（线程退出时还有块在外面）
};

pub fn gpa_stats() GpaStats {
    lock();
    defer unlock();
    return .{ .reserved, .pages_used, .pages_cached = free_committed, .pages_abandoned = abandoned_count };
}

const mem_reserve: u32 = 0x2000;
const mem_commit: u32 = 0x1000;
const mem_decommit: u32 = 0x4000;
const page_noaccess: u32 = 0x01;
const page_readwrite: u32 = 0x04;

extern fn VirtualAlloc(addr: ?*anyopaque, size: usize, kind: u32, protect: u32) ?*anyopaque;
extern fn VirtualFree(addr: *anyopaque, size: usize, kind: u32) i32;
extern fn SwitchToThread() i32;
@link_name("bs_mmap") extern fn mmap(addr: ?*anyopaque, len: usize, prot: i32, flags: i32, fd: i32, off: i64) usize; // 经运行时（64 位的 off_t）；地址当整数：MAP_FAILED 是 -1
extern fn madvise(addr: *anyopaque, len: usize, advice: i32) i32;
extern fn sched_yield() i32;

// ---------------------------------------------------------------- 协程的帧（拆包时从 std.core.co 挪过来：要 Gpa 的线程堆）

// 协程的帧（编译器生成的 async fn 调，大小是编译期的常量）：先看这个线程的帧缓存，没有再找 Gpa（线程堆，按大小分档、
// 同一个线程不加锁，大的找系统；直接调 Gpa 的方法，不经接口值）。要不到 panic（协程没有分配失败的出路）
pub fn frame_alloc(size: usize) *anyopaque {
    const k = (size + 15) / 16;
    if (builtin.sanitize == .none and k >= 1 and k <= cache_classes) {
        const c = &frame_cache;
        if (c.heads[k - 1]) |n| {
            c.heads[k - 1] = n.next;
            c.counts[k - 1] -= 1;
            return n as *anyopaque;
        }
        return gpa_alloc(k * 16); // 按档的大小要：放回来以后这一档的谁都能用
    }
    return gpa_alloc(size);
}

// 还帧（带着大小，分得清走的哪一档）
pub fn frame_free(p: *anyopaque, size: usize) void {
    const k = (size + 15) / 16;
    var g: Gpa = .{};
    if (builtin.sanitize == .none and k >= 1 and k <= cache_classes) {
        const c = &frame_cache;
        if (c.counts[k - 1] < cache_depth) {
            const n = p as *CacheNode;
            n.next = c.heads[k - 1];
            c.heads[k - 1] = n;
            c.counts[k - 1] += 1;
            return;
        }
        g.free(p as [*]u8, k * 16, 16);
        return;
    }
    g.free(p as [*]u8, size, 16);
}

fn gpa_alloc(size: usize) *anyopaque {
    var g: Gpa = .{};
    const p = g.alloc(size, 16) orelse #panic("out of memory for a coroutine frame");
    return p as *anyopaque;
}

// 帧的缓存：每个线程按 16 字节一档（到 512 字节）留着最近放掉的几块（每档最多 16 块），生成器、任务反复建又放时
// 不再每次进分配器（2026-12-13 量的：经 Gpa 要一块、放一块约 12 ns，一个只产 3 个值的生成器整个用一次约 30 ns）。
// 代替 plan.md 原来想的“当场消费的生成器帧放在调用方的栈上”（自己定的）：那个只管当场 for 的生成器、跨模块还要导出帧的大小，
// 这个对所有协程都管用。任务换了线程跑完，帧放进那个线程的缓存也行（每档有上限，满了还给 Gpa）；线程退出时缓存里的不还
// （一个线程最多 32 档 × 16 块）。开消毒器时不缓存：放掉的帧马上还回去，ASan 查得到用了已经放掉的帧
const cache_classes = 32;
const cache_depth = 16;

const CacheNode = struct { next: ?*CacheNode };

const FrameCache = struct {
    heads: [cache_classes]?*CacheNode = #zero([cache_classes]?*CacheNode),
    counts: [cache_classes]u8 = #zero([cache_classes]u8),
};

threadlocal var frame_cache: FrameCache = .{};

//*
通用分配器 Gpa（std.md 第 5 节，自己写，参考 mimalloc v3）：线程安全、按大小分档、每个线程自己的堆。

    const a = mem.gpa();
    const xs = mem.alloc(a, u32, 100);
    // 用完后调用 mem.free(a, xs)，提前返回也要释放。

三层：
- 区：一次向系统要一大段地址（256 MB，只保留、不提交），切成 64 KB 的格子，位图记哪格分出去了、哪格提交着；整个进程共用、带锁
  （只有拿格子、还格子时进锁，提交和归还物理内存都在锁外面）。区的第一格放区自己的记录。还回来的先留着提交的（下次拿不用再提交），
  最多留到和正用着的一样多（至少 4 MB、最多 256 MB），再还回来的就把物理内存还给系统（Windows 上 MEM_DECOMMIT、Linux 上 MADV_DONTNEED；
  地址留着）；正用着的降下来、留着的过了该留的两倍，一次扫到该留的那么多。稳稳跑着的程序不来回折腾，用完了照样还。
- 页：页头在页的开头，后面是一样大的块。8 KB 以下的块一页是一格，到 64 KB 的一页是八格（512 KB）；页按自己的大小对齐，
  块所在的页就是地址往下取整（放的时候带着大小，知道是哪种页），不用块头。
  同一个线程分配、放回不用锁（页里的空闲链表）；别的线程放回的挂在那页的 thread_free 上（无锁的栈），页的主人分配时收回来。
  分配时能给块的页挪到这档的链表头；一页的块全放回了、又不是链表头（最近分配用的那页留着，免得来回拿还）就还给区。
- 堆：每个线程一个（第一次分配时建），每档一串页。线程退出时（std.core.thread 起的线程、经钩子登记的 C 线程）：
  全空的页还给区，还有块在外面的页放弃：挂到全局的“没主的页”上，别的线程那档缺页时先收养；没主的时候块放完了就还给区。
- 大块（64 KB 到 2 MB）：一块自己占几个连着的格子，前面是页头。放回的先留在放它的线程手里（span_keep），同样大小的下次直接拿，
  不碰锁；满了还给区。

44 档：16..128 每 16 一档，往上每翻一倍分四档，到 64 KB；大块也是每翻一倍四种格数。更大的、对齐要求超过 16 的直接找系统（接口的 free
带着大小和对齐，知道该还给谁）。32 位和 WebAssembly 上地址金贵，只有到 8 KB 的那 32 档，更大的都找系统。
8 KB 到 2 MB 2027-01-02 才自己管：以前找系统，Windows 的堆对这种块只有一把锁——16 个线程各要各的 48 KB，一次 135 微秒（单线程 1.2），
一个请求一块区的服务器、几个线程一起读文件的工具都撞上它。

debug 档的检查（都 panic）：放回的指针不是块的开头、放回时给的大小和分配时不在一档、放了两次、放回以后又写过（放回时填 0xDD，再分出去时查）。
开了消毒器（--sanitize）时全都找系统（消毒器拦 malloc 这一族，看得见每块的边界）。
边界：线程正退出的那一下，别人刚放回的最后几块可能没算上，那页要等有人要这一档时才收走；主线程退出不交页（进程跟着结束）；没登记的 C 线程退出时它的页留着没主。
*//

import builtin;
import std.sys;
import std.core.prof;
import std.core.mem.{Allocator, c_allocator};
import std.core.mem.owners;

const page_size: usize = 64 * 1024; // 一格
const roomy = #size_of(usize) == 8; // 地址够用：8 KB 以上的也自己管
const one_slot: usize = 32; // 前面这么多档一页是一格，往后的一页八格
const medium_slots: usize = 8;
const classes: usize = if (roomy) 44 else one_slot;
const small_max: usize = if (roomy) 64 * 1024 else 8192; // 一页里切好几块的最大到这
const most_slots: usize = 32;
const large_max: usize = if (roomy) most_slots * page_size - header else small_max; // 再大的直接找系统
const span_kinds: usize = 15; // 大块的格数有几种：2..8、10 12 14 16、20 24 28 32
const span_keep: isize = 4 * 1024 * 1024; // 放回的大块一个线程手里至少能留这么多；正用着的多的留它的四分之一，最多 32 MB
const header: usize = 128; // 页头占的地方（块从这里开始）
const arena_size: usize = if (builtin.os == .wasi) 16 * 1024 * 1024 else 256 * 1024 * 1024; // wasm：保留就是真的长线性内存（vm.bsl 的 wasm 那支），一个区小一些
const arena_words: usize = arena_size / page_size / 64; // 位图的字数
const freed_byte: u8 = 0xDD; // debug 档放回的块填的
const check_key: usize = #trunc(usize, 0x5EED_F2EE_B10C_CAFE); // debug 档放回的块第二个字写 地址 ^ 它（再放一次就认得出）

// ---------------------------------------------------------------- 区（一大段地址，切成页）

const Arena = struct {
    base: usize, // 第 0 页的地址（64 KB 对齐；第 0 页放这个记录）
    used: [arena_words]u64, // 分出去的格子
    committed: [arena_words]u64, // 提交着的页（没分出去、提交着的是留着下次用的）
    free: usize, // 还有几格没分出去
    next: ?*Arena,
};

var arenas: ?*Arena = null;
var arena_lock: u32 = 0;
var reserved: usize = 0; // 向系统保留的地址
var pages_used: usize = 0; // 分出去的格子（在哪个线程的堆里，或者没主）
var free_committed: usize = 0; // 没分出去、还提交着的格子

fn lock() void {
    while (#atomic_rmw(&arena_lock, .xchg, 1, .acquire) != 0) {
        var spins: u32 = 0;
        while (#atomic_load(&arena_lock, .relaxed) != 0) { // 锁里只动位图，很快就放：先原地等一会儿
            if (spins < 200) { #spin_hint(); spins += 1; } else sys.yield_cpu();
        }
    }
}

fn unlock() void {
    #atomic_store(&arena_lock, 0, .release);
}

// 向系统要一个区（拿着锁调）：保留 arena_size 的地址、按一页对齐，第 0 页（这个记录）提交上（按系统：vm.windows.bsl、vm.bsl）
fn new_arena() ?*Arena {
    // 八格一页的要按自己的大小对齐：多保留一页，起点往上凑齐（只是地址）
    const medium = medium_slots * page_size;
    const extra = if (roomy) medium - page_size else 0;
    const raw = vm_reserve(arena_size + extra, page_size) ?? return null;
    const base = if (roomy) raw.div_ceil(medium) * medium else raw;
    if (!vm_commit(base, #size_of(Arena))) return null;
    const ar = #ptr_from_int(*Arena, base);
    ar.* = .{
        .base, .used = #zero([arena_words]u64), .committed = #zero([arena_words]u64), .free = arena_words * 64 - 1,
        .next = arenas
    };
    ar.used[0] = 1; // 第 0 页是这个记录
    ar.committed[0] = 1;
    arenas = ar;
    reserved += arena_size;
    return ar;
}

// 在 ar 里找 n 个连着的空格子（n 是 1、8 或者大块的格数），给头一个的号。拿着锁调。
// 一格的从前往后找、先找提交着的；八格的正好是位图里一个空的字节；大块从后往前找——小的挤在前头，不把后面切碎
fn find_slots(ar: *const Arena, n: usize, committed_only: bool) ?usize {
    if (n == 1) {
        for i in [0..arena_words) {
            const free = if (committed_only) ~ar.used[i] & ar.committed[i] else ~ar.used[i];
            if (free != 0) return i * 64 + #ctz(free) as usize;
        }
        return null;
    }
    if (committed_only) return null;
    if (n == medium_slots) {
        for i in [0..arena_words) {
            const busy = ar.used[i];
            // 每个字节里有没有 1：低 7 位加上去进到最高位，再并上最高位自己
            const low: u64 = 0x7f7f_7f7f_7f7f_7f7f;
            const some = (((busy & low) + low) | busy) & ~low;
            if (some != ~low) return i * 64 + #ctz(~some & ~low) as usize / 8 * 8;
        }
        return null;
    }
    for k in [0..arena_words) {
        const i = arena_words - 1 - k;
        // 这个字和下一个字接成 128 位，空的是 1；和自己错开几位并几次，还是 1 的就是连着 n 个空位的头一个
        var x = ~ar.used[i] as u128;
        if (i + 1 < arena_words) x |= (~ar.used[i + 1] as u128) << 64;
        var wide: usize = 1;
        while (wide < n and x != 0) {
            const by = #min(wide, n - wide);
            x &= x >> by as u7;
            wide += by;
        }
        const starts = #trunc(u64, x);
        if (starts != 0) return i * 64 + 63 - #clz(starts) as usize;
    }
    return null;
}

// [idx, idx + n) 在位图 map 里的每一段：字的号、这个字里的掩码
fn each_word(idx: usize, n: usize, f: Fn(usize, u64) void) void {
    var at = idx;
    const end = idx + n;
    while (at < end) {
        const bit = at % 64;
        const k = #min(end - at, 64 - bit);
        f(at / 64, (if (k == 64) ~(0 as u64) else ((1 as u64) << k as u6) - 1) << bit as u6);
        at += k;
    }
}

// 拿 n 个连着的格子：标成分出去的（拿着锁），没提交的提交上（放了锁再做，这几格已经是我们的了）
fn slots_acquire(n: usize) ?*Page {
    lock();
    var got: ?struct { ar: *Arena, idx: usize } = null;
    for committed_only in [_]bool{ true, false } {
        if (committed_only and (n != 1 or free_committed == 0)) continue;
        var it = arenas;
        while (it) |ar| : (it = ar.next) {
            if (ar.free < n) continue;
            if (find_slots(ar, n, committed_only)) |idx| { got = .{ .ar, .idx }; break; }
        }
        if (got != null) break;
    }
    if (got == null) if (new_arena()) |ar| { got = .{ .ar, .idx = find_slots(ar, n, false).! }; };
    const x = got ?? { unlock(); return null; };
    var ready: usize = 0; // 本来就提交着的有几格
    each_word(x.idx, n, |i, mask| => {
        ready += #pop_count(x.ar.committed[i] & mask) as usize;
        x.ar.committed[i] |= mask;
        x.ar.used[i] |= mask;
    });
    free_committed -= ready;
    pages_used += n;
    x.ar.free -= n;
    unlock();
    const addr = x.ar.base + x.idx * page_size;
    if (ready < n and !vm_commit(addr, n * page_size)) { // 已经提交着的再提交一次没有影响
        lock();
        slots_return(x.ar, x.idx, n, false);
        unlock();
        return null;
    }
    const pg = #ptr_from_int(*Page, addr);
    pg.arena = x.ar;
    pg.slots = n;
    return pg;
}

// 格子空出来了（拿着锁）。kept：还提交着
fn slots_return(ar: *Arena, idx: usize, n: usize, kept: bool) void {
    each_word(idx, n, |i, mask| => {
        ar.used[i] &= ~mask;
        if (!kept) ar.committed[i] &= ~mask;
    });
    if (kept) free_committed += n;
    pages_used -= n;
    ar.free += n;
}

// 还回来的留着提交的，最多留几格（拿着锁问）
fn keep_most() usize { return pages_used.clamp(64, 4096); }

// 还一页（或者一个大块）：留够了就把物理内存还给系统——放了锁做，这几格还标着分出去，别人拿不到
fn page_release(pg: *Page) void {
    const ar = pg.arena;
    const n = pg.slots;
    const addr = #int_from_ptr(pg);
    const idx = (addr - ar.base) / page_size;
    #atomic_store(&pg.heap, null, .relaxed);
    lock();
    const keep = free_committed + n <= keep_most();
    if (!keep) {
        unlock();
        vm_decommit(addr, n * page_size);
        lock();
    }
    slots_return(ar, idx, n, keep);
    const over = free_committed > keep_most() * 2;
    unlock();
    if (over) trim();
}

// 留多了的还给系统。一次拿位图里一个字的：先标成分出去，放了锁再还
@cold
@inline(.never)
fn trim() void {
    while (true) {
        lock();
        var got: ?struct { ar: *Arena, i: usize, mask: u64 } = null;
        if (free_committed > keep_most()) {
            var it = arenas;
            while (it) |ar| : (it = ar.next) {
                for k in [0..arena_words) { // 从后往前：大块在那头
                    const i = arena_words - 1 - k;
                    const mask = ar.committed[i] & ~ar.used[i];
                    if (mask != 0) { got = .{ .ar, .i, .mask }; break; }
                }
                if (got != null) break;
            }
        }
        const x = got ?? { unlock(); return; };
        const n = #pop_count(x.mask) as usize;
        x.ar.used[x.i] |= x.mask;
        x.ar.free -= n;
        pages_used += n;
        free_committed -= n;
        unlock();
        var left = x.mask;
        while (left != 0) { // 一截一截连着的
            const from = #ctz(left) as usize;
            const k = #ctz(~(left >> from as u6)) as usize;
            vm_decommit(x.ar.base + (x.i * 64 + from) * page_size, k * page_size);
            left = if (from + k >= 64) 0 else left >> (from + k) as u6 << (from + k) as u6;
        }
        lock();
        x.ar.used[x.i] &= ~x.mask;
        x.ar.committed[x.i] &= ~x.mask;
        x.ar.free += n;
        pages_used -= n;
        unlock();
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
    slots: usize, // 占几格
    block_size: usize,
    bump: usize, // 还没切出去过的第一块（从页的开头算）
    used: usize, // 切出去、还没放回的块数（别的线程放回、还没收回来的也算在里面）
    class: usize,
};

const Heap = struct {
    pages: [classes]?*Page, // 每档的页，能给块的在前面
    spans: [span_kinds]?*Page, // 放回来、留着下次用的大块，照格数分（next 串着）
    span_bytes: usize,
    span_out: isize, // 这个线程拿走的大块减去它放的：留多少跟着它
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

// 大小 → 档（size 在 1..small_max）：8 KB 是最后一个一格的
fn class_of(size: usize) usize {
    if (size <= 128) return (size + 15) / 16 - 1;
    const p = 63 - (#clz((size - 1) as u64) as usize); // size - 1 的最高位
    const step = (1 as usize) << (p - 2);
    return 8 + (p - 7) * 4 + ((size - 1) / step + 1 - 5);
}

fn heap() ?*Heap {
    if (local_heap) |h| return h;
    const raw = c_allocator().alloc(#size_of(Heap), 64) ?? return null;
    const h = raw as *Heap;
    h.* = #zero(Heap);
    local_heap = h;
    return h;
}

// 这一档的页多大
fn page_bytes(c: usize) usize { return if (c < one_slot) page_size else medium_slots * page_size; }

fn page_of(p: [*]u8, size: usize) *Page {
    return #ptr_from_int(*Page, #int_from_ptr(p) & ~(page_bytes(class_of(size)) - 1));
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
    const pg = slots_acquire(page_bytes(c) / page_size) ?? return null;
    owners.grew(#int_from_ptr(pg), page_bytes(c));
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
    if (got != null) {
        unlink_page(&abandoned[c], got);
        #atomic_store(&abandoned_count, abandoned_count - 1, .relaxed);
        #atomic_store(&got.heap, h, .relaxed); // 在锁里换：往没主的页里放块的（free_orphan）靠它认
    }
    unlock();
    const pg = got ?? return null;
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
    const end = pg.slots * page_size;
    if (pg.free == null and pg.bump + pg.block_size > end) collect(pg);
    if (pg.free) |b| {
        pg.free = b.next;
        pg.used += 1;
        if (builtin.mode == .debug) check_reuse(pg, b);
        return b as [*]u8;
    }
    if (pg.bump + pg.block_size <= end) {
        const at = #ptr_from_int([*]u8, #int_from_ptr(pg) + pg.bump);
        pg.bump += pg.block_size;
        pg.used += 1;
        if (builtin.mode == .debug) (at as *FreeBlock).check = 0; // 页可能是别的档还回来的：旧块留下的 check 可能正好对上
        return at;
    }
    return null;
}

fn alloc_small(size: usize) ?[*]u8 {
    const h = heap() ?? return null;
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
    const pg = new_page(h, c) ?? return null;
    return take(pg);
}

fn free_small(p: [*]u8, size: usize) void {
    const pg = page_of(p, size);
    const b = p as *FreeBlock;
    if (builtin.mode == .debug) check_free(pg, p, size);
    if (local_heap) |h| {
        if (#atomic_load(&pg.heap, .relaxed) == local_heap) { // 自己的：直接放回（没主的页是 null，这里 local_heap 不是）
            b.next = pg.free;
            pg.free = b;
            pg.used -= 1;
            if (pg.used == 0 and pg.prev != null) { // 全空了、不是最近分配用的那页：还给区
                unlink_page(&h.pages[pg.class], pg);
                owners.shrank(#int_from_ptr(pg), pg.slots * page_size);
                page_release(pg);
            }
            return;
        }
    }
    if (#atomic_load(&pg.heap, .relaxed) == null and free_orphan(pg, b)) return;
    var head = #atomic_load(&pg.thread_free, .relaxed); // 别的线程的：推到那页的 thread_free 上
    while (true) {
        b.next = head;
        if (#atomic_cmpxchg_weak(&pg.thread_free, head, b, .release, .relaxed)) |now| {
            head = now;
        } else {
            return;
        }
    }
}

// ---------------------------------------------------------------- 大块：自己占几个连着的格子

// 放得下 size（连页头）要几格，每翻一倍四种
fn slots_for(size: usize) usize {
    const n = (size + header).div_ceil(page_size);
    if (n <= 8) return n;
    const step = (1 as usize) << (61 - #clz((n - 1) as u64) as usize); // 最高位再往下两位
    return n.div_ceil(step) * step;
}

fn span_kind(n: usize) usize {
    if (n <= 8) return n - 2;
    const p = 63 - #clz((n - 1) as u64) as usize;
    return 7 + (p - 3) * 4 + n / ((1 as usize) << (p - 2)) - 5;
}

fn alloc_large(size: usize) ?[*]u8 {
    const h = heap() ?? return null;
    const n = slots_for(size);
    const k = span_kind(n);
    const pg = h.spans[k] ?? slots_acquire(n) ?? return null;
    if (h.spans[k] == pg) {
        h.spans[k] = pg.next;
        h.span_bytes -= n * page_size;
    }
    h.span_out += (n * page_size) as isize;
    pg.next = null;
    pg.used = 1;
    owners.grew(#int_from_ptr(pg), n * page_size);
    return #ptr_from_int([*]u8, #int_from_ptr(pg) + header);
}

fn free_large(p: [*]u8, size: usize) void {
    const at = #int_from_ptr(p) - header;
    const pg = #ptr_from_int(*Page, at);
    if (builtin.mode == .debug) {
        if (at % page_size != 0)
            #panic("Gpa: freeing a pointer that isn't the start of a block it handed out" ++ where);
        if (pg.used != 1) #panic("Gpa: block freed twice" ++ where);
        if (slots_for(size) != pg.slots)
            #panic("Gpa: freeing with a size from another size class than the allocation (the size passed to free must be the allocated one)"
                ++ where);
        p[0..#min(size, page_size)].fill(freed_byte); // 开头一截就够认出来
    }
    pg.used = 0;
    const bytes = pg.slots * page_size;
    owners.shrank(at, bytes);
    const h = local_heap ?? return page_release(pg);
    h.span_out -= bytes as isize;
    const k = span_kind(pg.slots);
    pg.next = h.spans[k];
    h.spans[k] = pg;
    h.span_bytes += bytes;
    const most = (h.span_out / 4).clamp(span_keep, span_keep * 8) as usize;
    if (h.span_bytes > most) give_spans(h, most);
}

// 手里留多了的还给区，大的先还：正用着的少下来，留的也跟着少
@cold
@inline(.never)
fn give_spans(h: *Heap, most: usize) void {
    for k in [0..span_kinds) {
        const list = &h.spans[span_kinds - 1 - k];
        while (list.*) |pg| {
            if (h.span_bytes <= most) return;
            list.* = pg.next;
            h.span_bytes -= pg.slots * page_size;
            page_release(pg);
        }
    }
}

// 没主的页（主人退出时放弃的）：拿着锁直接放回，块都放完了就把页还给区——等别的线程来收养的话，没人再要这一档就一直占着。
// 刚好被收养走了是 false，照别的线程的页放
@cold
@inline(.never)
fn free_orphan(pg: *Page, b: *FreeBlock) bool {
    lock();
    if (#atomic_load(&pg.heap, .relaxed) != null) { unlock(); return false; }
    collect(pg);
    b.next = pg.free;
    pg.free = b;
    pg.used -= 1;
    const empty = pg.used == 0;
    if (empty) {
        unlink_page(&abandoned[pg.class], pg);
        #atomic_store(&abandoned_count, abandoned_count - 1, .relaxed);
    }
    unlock();
    if (empty) {
        owners.shrank(#int_from_ptr(pg), pg.slots * page_size);
        page_release(pg);
    }
    return true;
}

// debug 档：放回的是不是这页分出去的块、大小对不对、是不是放第二次；查过的块填上 freed_byte、记下 check
fn check_free(pg: *Page, p: [*]u8, size: usize) void {
    const off = #int_from_ptr(p) - #int_from_ptr(pg);
    if (off < header or (off - header) % pg.block_size != 0)
        #panic("Gpa: freeing a pointer that isn't the start of a block it handed out" ++ where);
    if (class_size(class_of(size)) != pg.block_size)
        #panic("Gpa: freeing with a size from another size class than the allocation (the size passed to free must be the allocated one)"
            ++ where);
    const b = p as *FreeBlock;
    if (b.check == #int_from_ptr(p) ^ check_key) #panic("Gpa: block freed twice" ++ where);
    b.check = #int_from_ptr(p) ^ check_key;
    for *x in p[#size_of(FreeBlock)..pg.block_size] { x.* = freed_byte; }
}

// debug 档：从空闲链表再分出去的块，放回以后没人写过
const where = " ('basalt run --leaks' says where it was allocated, and freed)";

fn check_reuse(pg: *Page, b: *FreeBlock) void {
    const bytes = b as [*]u8;
    for x in bytes[#size_of(FreeBlock)..pg.block_size] {
        if (x != freed_byte) #panic("Gpa: a block was written after it was freed (use after free)");
    }
    b.check = 0;
}

// 谁给：一页里切出来的、自己占几格的、系统。开了消毒器（--sanitize）时一律找系统：自己切的页里的越界、用已经放掉的，消毒器看不见
const Source = enum { page, span, system };

fn source_of(size: usize, align: usize) Source {
    if (align > 16 or size > large_max or builtin.sanitize != .none) return .system;
    return if (size <= small_max) .page else .span;
}

// ---------------------------------------------------------------- 接口

// 通用分配器：用 mem.gpa() 拿接口值（全局一个，线程安全）
pub const Gpa = struct {
    pub fn alloc(self: *Gpa, size: usize, align: usize) ?[*]u8 {
        _ = self;
        const p = switch (source_of(size, align)) {
            .page => alloc_small(size), .span => alloc_large(size), .system => c_allocator().alloc(size, align)
        };
        if (builtin.profile) { // --profile：分配报给 Tracy
            if (p != null) prof.alloc(p, size);
        }
        return p;
    }

    pub fn resize(self: *Gpa, p: [*]u8, old: usize, new: usize, align: usize) bool {
        _ = self;
        _ = p;
        // free 只看到新大小：换了给的人、换了档的必须让 realloc 搬，不能把系统的指针交给 free_small
        const by = source_of(old, align);
        if (new == 0 or by != source_of(new, align)) return false;
        return switch (by) {
            .page => class_of(new) == class_of(old), .span => slots_for(new) == slots_for(old), .system => new <= old
        };
    }

    pub fn free(self: *Gpa, p: [*]u8, size: usize, align: usize) void {
        _ = self;
        if (builtin.profile) prof.free(p);
        switch (source_of(size, align)) {
            .page => free_small(p, size), .span => free_large(p, size), .system => c_allocator().free(p, size, align)
        }
    }
};

var gpa_state: Gpa = .{};

// basalt run --leaks 时 debug 档的换成它：每块都记着在哪要的（状态在运行时里，同测试分配器）
const Checked = struct {
    pub fn alloc(self: *Checked, size: usize, align: usize) ?[*]u8 {
        return bs_test_alloc(self as *anyopaque, size, align);
    }
    pub fn resize(self: *Checked, p: [*]u8, old: usize, new: usize, align: usize) bool {
        return bs_test_resize(self as *anyopaque, p, old, new, align);
    }
    pub fn free(self: *Checked, p: [*]u8, size: usize, align: usize) void {
        bs_test_free(self as *anyopaque, p, size, align);
    }
};

extern fn bs_checked_heap() ?*anyopaque;
extern fn bs_test_alloc(state: *anyopaque, size: usize, align: usize) ?[*]u8;
extern fn bs_test_resize(state: *anyopaque, p: [*]u8, old: usize, new: usize, align: usize) bool;
extern fn bs_test_free(state: *anyopaque, p: [*]u8, size: usize, align: usize) void;

/// 通用分配器（线程安全、每个线程自己的堆）。`basalt run --leaks x.bsl` 跑的时候每块都记着在哪要的：程序结束时说还有什么没放，
/// 放了两次、给的大小不对当场停下说是哪一块
pub fn gpa() Allocator {
    if (comptime builtin.os == .none) return c_allocator(); // 没有系统的（网页、单片机）：一个线程，没有虚拟内存可保留
    if (comptime builtin.mode == .debug) if (bs_checked_heap()) |x| return (x as *Checked) as Allocator;
    return &gpa_state as Allocator;
}

//*
线程要退出时调：全空的页还给区，还有块在外面的页放弃（别的线程缺这一档的页时收养）。
std.core.thread 起的线程、经钩子 bs_thread_leave 的 C 线程自己会调；之后这个线程再分配会建新的堆
*//
pub fn gpa_thread_exit() void {
    const h = local_heap ?? return;
    local_heap = null;
    for c in [0..classes) {
        var it = h.pages[c];
        while (it) |pg| {
            it = pg.next;
            lock();
            #atomic_store(&pg.heap, null, .relaxed); // 和放进那一串一起：free_orphan 看见没主就一定在里面
            collect(pg);
            const empty = pg.used == 0;
            if (!empty) {
                push_page(&abandoned[c], pg);
                #atomic_store(&abandoned_count, abandoned_count + 1, .relaxed);
            }
            unlock();
            if (!empty) continue;
            owners.shrank(#int_from_ptr(pg), pg.slots * page_size);
            page_release(pg);
        }
    }
    give_spans(h, 0);
    c_allocator().free(h as [*]u8, #size_of(Heap), 64);
}

// 通用分配器现在的样子（gpa_stats 给的）
pub const GpaStats = struct {
    reserved: usize, // 向系统保留的地址（字节）
    pages_used: usize, // 分出去的 64 KB 格子（在线程的堆里，或者没主）
    pages_cached: usize, // 还回来、还提交着留着下次用的格子
    pages_abandoned: usize, // 没主的页（线程退出时还有块在外面）
};

pub fn gpa_stats() GpaStats {
    lock();
    defer unlock();
    return .{ .reserved, .pages_used, .pages_cached = free_committed, .pages_abandoned = abandoned_count };
}

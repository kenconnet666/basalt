//! 通用分配器 Gpa（std.md 第 5 节，自己写，参考 mimalloc）：线程安全、按大小分档、每个线程自己的堆。
//!
//!     const a = mem.gpa();
//!     const xs = try mem.alloc(a, u32, 100);
//!     defer mem.free(a, xs);
//!
//! 做法：每个线程一个堆（第一次分配时建），每档一串 64 KB 的页；页按 64 KB 对齐，块所在的页就是地址往下取整，不用块头。
//! 同一个线程分配、放回不用锁（页里的空闲链表）；别的线程放回的块挂在那页的 thread_free 上（无锁的栈），
//! 页的主人自己的空闲块用完时一次收回来。32 档：16..128 每 16 一档，往上每翻一倍分四档，到 8 KB；
//! 更大的、对齐要求超过 16 的直接找系统（接口的 free 带着大小，分得清走的哪条路）。
//! 边界：线程退出后它的页留着（别的线程放回的块照样挂上去，只是没人再用）；空页留在堆里下次用，不还给系统。
//! 开了消毒器（--sanitize）时全都找系统（消毒器拦 malloc 这一族，看得见每块的边界）。
//! 还没做：线程退出时把页交给后来的线程（mimalloc 的 abandoned 页）、空页还给系统、一次要一大段地址再切页、
//! 调试档的越界 / 重复放回检查、统计。

import builtin;
import std.prof;

extern fn bs_sys_alloc(size: usize, align: usize) ?[*]u8; // 运行时的系统分配（按 align 对齐）
extern fn bs_sys_free(p: [*]u8, size: usize, align: usize) void;

const page_size: usize = 64 * 1024;
const small_max: usize = 8192; // 再大的直接找系统
const classes: usize = 32;

// 空闲块（放在块自己里）
const FreeBlock = struct { next: ?*FreeBlock };

// 页头（在页的开头），后面是一样大的块
const Page = struct {
    free: ?*FreeBlock, // 本线程放回的、可以直接用的
    thread_free: ?*FreeBlock, // 别的线程放回的（原子地推）
    heap: *Heap, // 哪个线程的
    next: ?*Page, // 同一档的下一页
    block_size: usize,
    bump: usize, // 还没切出去过的第一块（从页的开头算）
    used: usize, // 切出去、还没放回的块数（只算本线程知道的）
};

const header: usize = 64; // 页头占的地方（按 64 对齐，块从这里开始）

const Heap = struct {
    pages: [classes]?*Page, // 每档当前在用的那串页
    empty: ?*Page, // 空出来的页（换档再用）
};

threadlocal var local_heap: ?*Heap = null;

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
    for (&h.pages) |*p| p.* = null;
    h.empty = null;
    local_heap = h;
    return h;
}

fn page_of(p: [*]u8) *Page {
    return #ptr_from_int(*Page, #int_from_ptr(p) & ~(page_size - 1));
}

fn new_page(h: *Heap, c: usize) ?*Page {
    var pg: *Page = undefined;
    if (h.empty) |e| {
        h.empty = e.next;
        pg = e;
    } else {
        const raw = bs_sys_alloc(page_size, page_size) orelse return null;
        pg = raw as *Page;
    }
    pg.* = .{ .free = null, .thread_free = null, .heap = h, .next = h.pages[c], .block_size = class_size(c), .bump = header, .used = 0 };
    h.pages[c] = pg;
    return pg;
}

// 从一页里拿一块：自己的空闲链表、没切过的、别的线程放回的
fn take(pg: *Page) ?[*]u8 {
    if (pg.free) |b| {
        pg.free = b.next;
        pg.used += 1;
        return b as [*]u8;
    }
    if (pg.bump + pg.block_size <= page_size) {
        const at = #ptr_from_int([*]u8, #int_from_ptr(pg) + pg.bump);
        pg.bump += pg.block_size;
        pg.used += 1;
        return at;
    }
    if (#atomic_load(&pg.thread_free, .relaxed) != null) {
        var it = #atomic_rmw(&pg.thread_free, .xchg, null, .acquire);
        while (it) |b| { // 收回来：每块都算本线程放回的
            it = b.next;
            b.next = pg.free;
            pg.free = b;
            pg.used -= 1;
        }
        return take(pg);
    }
    return null;
}

fn alloc_small(size: usize) ?[*]u8 {
    const h = heap() orelse return null;
    const c = class_of(size);
    var it = h.pages[c];
    while (it) |pg| {
        if (take(pg)) |b| return b;
        it = pg.next;
    }
    const pg = new_page(h, c) orelse return null;
    return take(pg);
}

fn free_small(p: [*]u8) void {
    const pg = page_of(p);
    const b = p as *FreeBlock;
    if (local_heap) |h| {
        if (pg.heap == h) { // 自己的：直接放回
            b.next = pg.free;
            pg.free = b;
            pg.used -= 1;
            return;
        }
    }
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

// 开了消毒器（--sanitize）时一律找系统：自己切的页里的越界、用已经放掉的，消毒器看不见
fn small(size: usize, align: usize) bool {
    return size <= small_max and align <= 16 and builtin.sanitize == .none;
}

/// 通用分配器：用 mem.gpa() 拿接口值（全局一个，线程安全）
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
        if (small(size, align)) free_small(p) else bs_sys_free(p, size, align);
    }
};

var gpa_state: Gpa = .{};

/// 通用分配器（线程安全、每个线程自己的堆）
pub fn gpa() Allocator {
    return &gpa_state as Allocator;
}

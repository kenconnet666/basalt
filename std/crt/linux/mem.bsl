//! malloc 这一族（std.core.mem.system 的系统分配、测试分配器的底层；basalt 的程序平时用 std.heap，这里不求快）。
//! 小块按档（16 字节到 32 KiB，每翻一倍四档）从 256 KiB 的块里切，放回的进这一档的空闲链表；大块直接 mmap、放的时候还给系统。
//! 每块前面 16 字节：[块的起点, 信息]——信息是档号 + 1（小块）或映射的字节数 | 最高位（大块）；按对齐要的块头放在对齐后的指针前面，
//! 起点指回原来的块。小块按线程缓存（同 glibc 的 tcache）：每档每个线程攒一点（64 KiB 左右，4～64 块），malloc / free 平时不碰锁；
//! 缓存空了从全局一次拿半满、满了还一半回去（全局的空闲链表和切块由一把锁管）；线程结束时缓存整个还回去（thread.bsl 调 flush_thread_cache）。

import .sys.{Lock, map, unmap, set_errno};

const header: usize = 16;
const big_bit: usize = (1 as usize) << (#bits(usize) - 1);
const sizes = [_]usize{
    16,    32,    48,    64,    80,    96,    112,   128,
    160,   192,   224,   256,   320,   384,   448,   512,
    640,   768,   896,   1024,  1280,  1536,  1792,  2048,
    2560,  3072,  3584,  4096,  5120,  6144,  7168,  8192,
    10240, 12288, 14336, 16384, 20480, 24576, 28672, 32768,
};
const chunk: usize = 256 * 1024;
const enomem: i32 = 12;

const Class = struct { free: usize = 0, next: usize = 0, end: usize = 0 }; // 空闲链表、还没切的 [next, end)

var classes: [sizes.len]Class = undefined;
var ready = false;
var lock: Lock = .{};

// 一个线程这一档攒着的块（单链，块的第一个字是下一个）
const Cache = struct { head: usize = 0, count: u32 = 0 };
threadlocal var cache: [sizes.len]Cache = #zero([sizes.len]Cache);

// 这一档每个线程最多攒几块：64 KiB 左右，至少 4、最多 64
fn limit(c: usize) u32 {
    return #trunc(u32, #max(4, #min(64, 65536 / sizes[c])));
}

fn class_of(n: usize) ?usize {
    for sz, i in sizes, [0..) {
        if (n <= sz) return i;
    }
    return null;
}

fn word(at: usize, i: usize) *usize {
    return #ptr_from_int(*usize, at + i * 8);
}

// 一块：返回块的起点（块头在这里，内容在 +16）。先从这个线程的缓存拿；空了从全局拿半满
fn take(c: usize) ?usize {
    const t = &cache[c];
    if (t.head == 0) {
        lock.lock();
        defer lock.unlock();
        for _ in [0 .. limit(c) / 2) {
            const b = take_locked(c) ?? break;
            word(b, 0).* = t.head;
            t.head = b;
            t.count += 1;
        }
        if (t.head == 0) return null;
    }
    const b = t.head;
    t.head = word(b, 0).*;
    t.count -= 1;
    return b;
}

fn take_locked(c: usize) ?usize {
    if (!ready) {
        for i in [0..sizes.len) { classes[i] = .{}; }
        ready = true;
    }
    const k = &classes[c];
    if (k.free != 0) {
        const b = k.free;
        k.free = word(b, 0).*;
        return b;
    }
    const step = sizes[c] + header;
    if (k.next + step > k.end) {
        const len = #max(chunk, 8 * step);
        const at = map(len) ?? return null;
        k.next = at;
        k.end = at + len;
    }
    const b = k.next;
    k.next += step;
    return b;
}

// 放回：进这个线程的缓存；攒多了还一半回全局
fn give(c: usize, b: usize) void {
    const t = &cache[c];
    word(b, 0).* = t.head;
    t.head = b;
    t.count += 1;
    if (t.count <= limit(c)) return;
    lock.lock();
    defer lock.unlock();
    for _ in [0 .. limit(c) / 2) { give_locked(c, t); }
}

fn give_locked(c: usize, t: *Cache) void {
    const b = t.head;
    t.head = word(b, 0).*;
    t.count -= 1;
    word(b, 0).* = classes[c].free;
    classes[c].free = b;
}

// 线程结束：这个线程攒着的都还回全局（别的线程接着用）
pub fn flush_thread_cache() void {
    lock.lock();
    defer lock.unlock();
    for c in [0..sizes.len) {
        const t = &cache[c];
        while (t.head != 0) give_locked(c, t);
    }
}

// 要 n 字节、按 align（2 的幂，≥ 16）对齐
fn allocate(n: usize, align: usize) ?[*]u8 {
    const extra = if (align > header) align else 0;
    const want = #checked_add(n, extra) ?? return fail();
    var block: usize = 0;
    var info: usize = 0;
    if (class_of(want)) |c| {
        block = take(c) ?? return fail();
        info = c + 1;
    } else {
        const len = (#checked_add(want, header + 4095) ?? return fail()) & ~(4095 as usize);
        block = map(len) ?? return fail();
        info = len | big_bit;
    }
    const at = (block + header + align - 1) & ~(align - 1);
    word(at - header, 0).* = block;
    word(at - header, 1).* = info;
    return #ptr_from_int([*]u8, at);
}

fn fail() ?[*]u8 {
    set_errno(enomem);
    return null;
}

// 这块从 q 起还能用多少字节
fn usable(q: usize) usize {
    const block = word(q - header, 0).*;
    const info = word(q - header, 1).*;
    const total = if (info & big_bit != 0) info & ~big_bit else sizes[info - 1] + header;
    return block + total - q;
}

pub export fn malloc(n: usize) ?[*]u8 {
    return allocate(n, header);
}

pub export fn free(ptr: ?[*]u8) void {
    const q = #int_from_ptr(ptr ?? return);
    const block = word(q - header, 0).*;
    const info = word(q - header, 1).*;
    if (info & big_bit != 0) {
        unmap(block, info & ~big_bit);
    } else {
        give(info - 1, block);
    }
}

export fn calloc(count: usize, size: usize) ?[*]u8 {
    const n = #checked_mul(count, size) ?? return fail();
    const ptr = allocate(n, header) ?? return null;
    if (word(#int_from_ptr(ptr) - header, 1).* & big_bit == 0) { // 大块是新映射的，本来就是零
        for i in [0..n) { ptr[i] = 0; }
    }
    return ptr;
}

export fn realloc(old: ?[*]u8, n: usize) ?[*]u8 {
    const o = old ?? return malloc(n);
    const have = usable(#int_from_ptr(o));
    if (n <= have and n >= have / 2) return o;
    const fresh = malloc(n) ?? return null;
    const keep = #min(have, n);
    for i in [0..keep) { fresh[i] = o[i]; }
    free(o);
    return fresh;
}

export fn posix_memalign(out: *?[*]u8, align: usize, n: usize) i32 {
    if (align < 8 or (align & (align - 1)) != 0) return 22; // EINVAL
    out.* = allocate(n, #max(align, header)) ?? return enomem;
    return 0;
}

export fn aligned_alloc(align: usize, n: usize) ?[*]u8 {
    if (align == 0 or (align & (align - 1)) != 0) return fail();
    return allocate(n, #max(align, header));
}

export fn malloc_usable_size(ptr: ?[*]u8) usize {
    return usable(#int_from_ptr(ptr ?? return 0));
}

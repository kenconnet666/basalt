//! WebAssembly 的堆（没有 C 库时：wasm32-wasi 不链 wasi-libc 的 malloc、裸的 wasm64-none）：从线性内存里切，不够了 memory.grow 多要页。
//! 每块前面 16 字节的头：[0] 可用的字节数，[1] 对齐分配时离原块的距离（0 是普通的块）。小块按 2 的幂分档（16 … 4096），
//! 放掉的进各档的空闲链；大块按 64 KiB 的页取整，放掉的进一条链、首次适配。新的从 __heap_base 起往后切，不够了 memory.grow。
//! 线性内存没有线程（wasip1 没有；共享内存的线程还没做）：这里不加锁。
//! 其他目标不会走到这里：#wasm_memory_* 只在 wasm 的构建里查（编译期知道条件的 if 只查走得到的那支）。

import builtin;

const is_wasm = builtin.arch == "wasm32" or builtin.arch == "wasm64";
const header: usize = 16;
const page: usize = 65536;
const classes: usize = 9; // 16 << 0 … 16 << 8
const max_small: usize = (16 as usize) << ((classes - 1) as u5);
const Free = struct { next: ?*Free };

extern var __heap_base: u8; // wasm-ld 给：数据段和栈以后

var top: usize = 0;
var end: usize = 0;
var small: [classes]?*Free = .{ null, null, null, null, null, null, null, null, null };
var large: ?*Free = null;

fn class_of(n: usize) usize {
    var c: usize = 0;
    while ((16 as usize) << (c as u5) < n) c += 1;
    return c;
}

fn words(block: usize) [*]usize {
    return #ptr_from_int([*]usize, block - header);
}

// 从尾巴上切 n 字节（含头），不够了按页多要
fn carve(n: usize) ?usize {
    if (!is_wasm) return null;
    if (top == 0) {
        top = (#int_from_ptr(&__heap_base) + 15) & ~(15 as usize);
        end = #wasm_memory_size() * page;
    }
    if (end - top < n) {
        const pages = (n - (end - top) + page - 1) / page;
        if (#wasm_memory_grow(pages) == ~(0 as usize)) return null;
        end += pages * page;
    }
    const at = top + header;
    top += n;
    return at;
}

pub fn heap_alloc(n: usize) ?[*]u8 {
    const want = if (n == 0) 1 else n;
    var at: usize = 0;
    var size: usize = 0;
    if (want <= max_small) {
        const c = class_of(want);
        size = (16 as usize) << (c as u5);
        if (small[c]) |f| {
            small[c] = f.next;
            at = #int_from_ptr(f);
        } else {
            at = carve(size + header) ?? return null;
        }
    } else {
        size = (want + header + page - 1) / page * page - header;
        var prev: ?*Free = null;
        var cur = large;
        while (cur) |f| : (cur = f.next) {
            if (words(#int_from_ptr(f))[0] >= size) {
                if (prev) |p| p.next = f.next else large = f.next;
                return #ptr_from_int([*]u8, #int_from_ptr(f));
            }
            prev = f;
        }
        at = carve(size + header) ?? return null;
    }
    const h = words(at);
    h[0] = size;
    h[1] = 0;
    return #ptr_from_int([*]u8, at);
}

pub fn heap_free(p: ?[*]u8) void {
    const q = p ?? return;
    const at = #int_from_ptr(q);
    const h = words(at);
    if (h[1] != 0) return heap_free(#ptr_from_int([*]u8, at - h[1])); // 对齐分配的：放掉原来那块
    const f = #ptr_from_int(*Free, at);
    if (h[0] <= max_small) {
        const c = class_of(h[0]);
        f.next = small[c];
        small[c] = f;
    } else {
        f.next = large;
        large = f;
    }
}

pub fn heap_calloc(count: usize, n: usize) ?[*]u8 {
    const total = #checked_mul(count, n) ?? return null;
    const p = heap_alloc(total) ?? return null;
    for i in [0..total) { p[i] = 0; }
    return p;
}

pub fn heap_usable(p: [*]u8) usize {
    return words(#int_from_ptr(p))[0];
}

pub fn heap_realloc(p: ?[*]u8, n: usize) ?[*]u8 {
    const old = p ?? return heap_alloc(n);
    if (n <= heap_usable(old)) return old;
    const fresh = heap_alloc(n) ?? return null;
    const keep = heap_usable(old);
    for i in [0..keep) { fresh[i] = old[i]; }
    heap_free(old);
    return fresh;
}

// 按 align 对齐（2 的幂）：多要 align 字节，挪到对齐的地方，头里记下离原块多远
pub fn heap_aligned(alignment: usize, n: usize) ?[*]u8 {
    if (alignment <= 16) return heap_alloc(n);
    const raw = heap_alloc(n + alignment + header) ?? return null;
    const base = #int_from_ptr(raw);
    const at = (base + header + alignment - 1) & ~(alignment - 1);
    const h = words(at);
    h[0] = n;
    h[1] = at - base;
    return #ptr_from_int([*]u8, at);
}

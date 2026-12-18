// 虚拟内存（堆的区用，index.bsl）：Windows 以外是 mmap 的私有匿名映射，madvise 退还（Windows 的在 vm.windows.bsl）。
// wasm 的线性内存没有“先保留地址、碰到才占”的说法，WASI 也没有真的 mmap：保留就是向 wasi-libc 要一块（aligned_alloc 按页对齐，
// 底下是 memory.grow，拿到就能读写），提交、退还什么都不做（线性内存只增不减）。wasm 那支按架构名写在这里：种子还不认 .wasm32 这个变体的标签

import builtin;
import std.core.mem;
import std.sys.posix;

const wasm = builtin.arch == "wasm32";

// 保留 len 字节的地址（按 page 对齐：多映射一页再往上取整）；映射时就能读写，碰到才占物理内存
pub fn vm_reserve(len: usize, page: usize) ?usize {
    if (wasm) return #int_from_ptr(aligned_alloc(page, len) ?? return null);
    const p = posix.mmap(null, len + page, 3, posix.map_private_anon, -1, 0); // 读写、私有匿名（标志按系统，posix.bsl）
    if (p == ~(0 as usize)) return null;
    return mem.align_forward(p, page);
}

// 提交：映射时就能读写，什么都不用做
pub fn vm_commit(addr: usize, len: usize) bool {
    _ = addr;
    _ = len;
    return true;
}

// 物理内存还给系统（MADV_DONTNEED：再碰是全 0 的）；wasm 的线性内存还不回去
pub fn vm_decommit(addr: usize, len: usize) void {
    if (wasm) return;
    _ = madvise(#ptr_from_int(*anyopaque, addr), len, 4);
}

extern fn madvise(addr: *anyopaque, len: usize, advice: i32) i32;
extern fn aligned_alloc(alignment: usize, size: usize) ?*anyopaque;

// 虚拟内存（堆的区用，index.bsl）的 wasm 版：wasm 的线性内存没有“先保留地址、碰到才占”的说法，WASI 也没有真的 mmap——
// 保留就是向 wasi-libc 要一块（aligned_alloc 按页对齐：底下是 memory.grow，拿到就能读写），提交、退还什么都不用做
// （线性内存只增不减）。index.bsl 在 wasm 上把一个区定得小一些（一下子长 256 MiB 太多）

// 保留 len 字节（按 page 对齐）
pub fn vm_reserve(len: usize, page: usize) ?usize {
    const p = aligned_alloc(page, len) ?? return null;
    return #int_from_ptr(p);
}

// 提交：要来的时候就能读写
pub fn vm_commit(addr: usize, len: usize) bool {
    _ = .{ addr, len };
    return true;
}

// 线性内存还不回去
pub fn vm_decommit(addr: usize, len: usize) void {
    _ = .{ addr, len };
}

extern fn aligned_alloc(alignment: usize, size: usize) ?*anyopaque;

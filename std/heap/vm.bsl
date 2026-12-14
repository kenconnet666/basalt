// 虚拟内存（堆的区用，index.bsl）：Windows 以外是 mmap 的私有匿名映射，madvise 退还（Windows 的在 vm.windows.bsl）

import std.core.mem;
import std.sys.posix;

// 保留 len 字节的地址（按 page 对齐：多映射一页再往上取整）；映射时就能读写，碰到才占物理内存
pub fn vm_reserve(len: usize, page: usize) ?usize {
    const p = mmap(null, len + page, 3, posix.map_private_anon, -1, 0); // 读写、私有匿名（标志按系统，posix.bsl）
    if (p == ~(0 as usize)) return null;
    return mem.align_forward(p, page);
}

// 提交：映射时就能读写，什么都不用做
pub fn vm_commit(addr: usize, len: usize) bool {
    _ = addr;
    _ = len;
    return true;
}

// 物理内存还给系统（MADV_DONTNEED：再碰是全 0 的）
pub fn vm_decommit(addr: usize, len: usize) void {
    _ = madvise(#ptr_from_int(*anyopaque, addr), len, 4);
}

@link_name("bs_mmap") extern fn mmap(addr: ?*anyopaque, len: usize, prot: i32, flags: i32, fd: i32, off: i64) usize; // 经运行时（64 位的 off_t）；地址当整数：MAP_FAILED 是 -1
extern fn madvise(addr: *anyopaque, len: usize, advice: i32) i32;

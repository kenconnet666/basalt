// 虚拟内存（堆的区用，index.bsl）：Windows 上 VirtualAlloc 保留、提交，VirtualFree 退还（别的系统的在 vm.bsl）

// 保留 len 字节的地址（按 page 对齐：Windows 保留的地址本来就按 64 KB 对齐，page 不超过它）；不能读写，用前提交
pub fn vm_reserve(len: usize, page: usize) ?usize {
    _ = page;
    const p = VirtualAlloc(null, len, mem_reserve, page_noaccess);
    if (p == null) return null;
    return #int_from_ptr(p);
}

// 提交 [addr, addr + len)：能读写了（碰到才占物理内存）
pub fn vm_commit(addr: usize, len: usize) bool {
    return VirtualAlloc(#ptr_from_int(*anyopaque, addr), len, mem_commit, page_readwrite) != null;
}

// 物理内存还给系统，地址还保留着（再用要先提交）
pub fn vm_decommit(addr: usize, len: usize) void {
    _ = VirtualFree(#ptr_from_int(*anyopaque, addr), len, mem_decommit);
}

const mem_reserve: u32 = 0x2000;
const mem_commit: u32 = 0x1000;
const mem_decommit: u32 = 0x4000;
const page_noaccess: u32 = 0x01;
const page_readwrite: u32 = 0x04;
extern fn VirtualAlloc(addr: ?*anyopaque, size: usize, kind: u32, protect: u32) ?*anyopaque;
extern fn VirtualFree(addr: *anyopaque, size: usize, kind: u32) i32;

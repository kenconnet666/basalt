// 这个模块也单独进入宿主运行时，不能依赖分配器接口、堆或诊断输出。
import builtin;
import .owners;
import .wasm_heap as wasm_heap;

pub const system_alloc = bs_sys_alloc;
pub const system_free = bs_sys_free;

// 系统分配器也是测试分配器的底层，保留 basalt_rt.h 的两个链接名。裸机和 GPU 不链接 C 库。
const hosted = builtin.os == .windows
    or builtin.os == .linux
    or builtin.os == .macos
    or builtin.os == .android
    or builtin.arch == "wasm32"; // wasm32：wasi-libc 的 malloc（按架构名：种子还不认 .wasi）
const bare_wasm = builtin.arch == "wasm64"; // wasm32 是 wasi（hosted）：C 库的 malloc 在 std/crt/wasi，也走 wasm_heap.bsl
const malloc_align = 2 * #size_of(usize);
// Windows 不经 C 库：进程堆（toolchain.md 第 3 节的 ④）。消毒器的构建照旧 malloc：ASan 只拦 malloc 这一族
const heap = builtin.os == .windows and builtin.sanitize == .none;

// 大块的记一笔（owners.bsl：内存是谁要的）
const tracked = hosted and builtin.arch != "wasm32";

export fn bs_sys_alloc(size: usize, align: usize) ?[*]u8 {
    const p = os_alloc(size, align) ?? return null;
    if (tracked and size >= owners.min_block) owners.grew(#int_from_ptr(p), size);
    return p;
}

export fn bs_sys_free(p: ?[*]u8, size: usize, align: usize) void {
    if (tracked and size >= owners.min_block) { if (p) |q| owners.shrank(#int_from_ptr(q), size); }
    os_free(p, size, align);
}

// 不记的：上面两个和 owners.bsl 自己的表用
pub fn os_alloc(size: usize, align: usize) ?[*]u8 {
    if (hosted) {
        // 指针差必须装得进 isize。对齐接口接受任意大小，不把 size 向上取整。
        const max = ~(0 as usize) >> 1;
        if (size > max or align > max or align == 0 or (align & (align - 1)) != 0) return null;
        const n = #max(size, 1);
        if (heap) {
            // HeapAlloc 按 16 对齐；更大的对齐多要 align 字节、往上对齐，真正的起点存在返回的指针前一个字里（前面至少空出 16 字节）
            if (align <= malloc_align) return HeapAlloc(GetProcessHeap(), 0, n);
            if (n > max - align) return null;
            const raw = HeapAlloc(GetProcessHeap(), 0, n + align) ?? return null;
            const at = (#int_from_ptr(raw) + align) & ~(align - 1);
            #ptr_from_int(*usize, at - #size_of(usize)).* = #int_from_ptr(raw);
            return #ptr_from_int([*]u8, at);
        }
        if (align <= malloc_align) return malloc(n);
        if (builtin.os == .windows) {
            return _aligned_malloc(n, align);
        } else {
            var ptr: ?[*]u8 = null;
            if (posix_memalign(&ptr, align, n) != 0) return null;
            return ptr;
        }
    }
    if (bare_wasm) { // 裸的 wasm64：线性内存上自己的堆（wasm_heap.bsl）
        const max = ~(0 as usize) >> 1;
        if (size > max or align > max or align == 0 or (align & (align - 1)) != 0) return null;
        return wasm_heap.heap_aligned(align, size);
    }
    return null;
}

pub fn os_free(p: ?[*]u8, size: usize, align: usize) void {
    _ = size;
    if (bare_wasm) {
        wasm_heap.heap_free(p);
        return;
    }
    if (heap) {
        const q = p ?? return;
        const raw = if (align <= malloc_align) q
            else #ptr_from_int([*]u8, #ptr_from_int(*const usize, #int_from_ptr(q) - #size_of(usize)).*);
        _ = HeapFree(GetProcessHeap(), 0, raw);
        return;
    }
    if (hosted) {
        if (builtin.os == .windows and align > malloc_align) {
            _aligned_free(p);
        } else {
            native_free(p);
        }
    }
}

extern fn malloc(size: usize) ?[*]u8;
@link_name("free") extern fn native_free(p: ?[*]u8) void;
extern fn posix_memalign(out: *?[*]u8, align: usize, size: usize) i32;
extern fn _aligned_malloc(size: usize, align: usize) ?[*]u8;
extern fn _aligned_free(p: ?[*]u8) void;
extern fn GetProcessHeap() *anyopaque;
extern fn HeapAlloc(heap: *anyopaque, flags: u32, size: usize) ?[*]u8;
extern fn HeapFree(heap: *anyopaque, flags: u32, p: [*]u8) i32;

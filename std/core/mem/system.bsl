// 这个模块也单独进入宿主运行时，不能依赖分配器接口、堆或诊断输出。
import builtin;

pub const system_alloc = bs_sys_alloc;
pub const system_free = bs_sys_free;

// 系统分配器也是测试分配器的底层，保留 basalt_rt.h 的两个链接名。裸机和 GPU 不链接 C 库。
const hosted = builtin.os == .windows or builtin.os == .linux or builtin.os == .macos or builtin.os == .android;
const malloc_align = 2 * #size_of(usize);

export fn bs_sys_alloc(size: usize, align: usize) ?[*]u8 {
    if (hosted) {
        // 指针差必须装得进 isize。对齐接口接受任意大小，不把 size 向上取整。
        const max = ~(0 as usize) >> 1;
        if (size > max or align > max or align == 0 or (align & (align - 1)) != 0) return null;
        const n = #max(size, 1);
        if (align <= malloc_align) return malloc(n);
        if (builtin.os == .windows) {
            return _aligned_malloc(n, align);
        } else {
            var ptr: ?[*]u8 = null;
            if (posix_memalign(&ptr, align, n) != 0) return null;
            return ptr;
        }
    }
    return null;
}

export fn bs_sys_free(p: ?[*]u8, size: usize, align: usize) void {
    _ = size;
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

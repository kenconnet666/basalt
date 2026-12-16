// #release
// #output: system allocator ok
// 原始接口允许零大小；有对齐要求时也不能把接近 usize 上限的请求回绕成小块。
import std.core.mem;
import std.io;

// 通过原始 ABI 测拒绝路径。LLVM 可以消去 Allocator 接口上未使用的一对分配和释放。
extern fn bs_sys_alloc(size: usize, align: usize) ?[*]u8;
extern fn bs_sys_free(p: ?[*]u8, size: usize, align: usize) void;

fn check(a: mem.Allocator, size: usize, align: usize) anyerror!void {
    const p = a.alloc(size, align) orelse return error.out_of_memory;
    const failed_with: ?anyerror = finish: {
        if (#int_from_ptr(p) % align != 0) break :finish error.bad_alignment;
        if (size != 0) {
            p[0] = 1;
            p[size - 1] = 2;
            if (p[size - 1] != 2) break :finish error.write_failed;
        }
        break :finish null;
    };
    a.free(p, size, align);
    if (failed_with) |failure| return failure;
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    // 同时验证接口调用。若拿到指针就输出地址，不能让优化器把返回值当成只和 null 比较。
    if (a.alloc(~(0 as usize), 64)) |ptr| {
        io.println($"unexpected allocation at {#int_from_ptr(ptr)}");
        a.free(ptr, ~(0 as usize), 64);
        return error.wrapped_allocation;
    }
    if (bs_sys_alloc(~(0 as usize), 64)) |p| {
        bs_sys_free(p, ~(0 as usize), 64);
        return error.wrapped_size;
    }
    if (bs_sys_alloc(1, 0) != null or bs_sys_alloc(1, 3) != null) return error.invalid_alignment;
    for ([_]usize{ 1, 2, 4, 8, 16, 32, 64, 4096 }) |align| {
        check(a, 0, align) catch |err| return err;
        check(a, 1, align) catch |err| return err;
        check(a, align + 1, align) catch |err| return err;
    }
    io.println("system allocator ok");
}

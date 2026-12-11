// 测试用的（docs/build.md 第 3 节）：#expect 的打印在运行时里；这里是测试分配器。

import std.core.mem;

extern fn bs_test_alloc(size: usize, align: usize) ?[*]u8;
extern fn bs_test_resize(p: [*]u8, old: usize, new: usize, align: usize) bool;
extern fn bs_test_free(p: [*]u8, size: usize, align: usize) void;

// 运行时的调试分配器（状态在运行时里，每个测试一份）
const TestAllocator = struct {
    pub fn alloc(self: *TestAllocator, size: usize, align: usize) ?[*]u8 {
        _ = self;
        return bs_test_alloc(size, align);
    }
    pub fn resize(self: *TestAllocator, p: [*]u8, old: usize, new: usize, align: usize) bool {
        _ = self;
        return bs_test_resize(p, old, new, align);
    }
    pub fn free(self: *TestAllocator, p: [*]u8, size: usize, align: usize) void {
        _ = self;
        bs_test_free(p, size, align);
    }
};

var test_state: TestAllocator = .{};

// 测试分配器：每个测试结束时查有没有没放的（打出分配处的 .bsl 行，这个测试算失败）、重复释放、释放的大小对不上
pub fn allocator() mem.Allocator {
    return &test_state as mem.Allocator;
}

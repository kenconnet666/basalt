//! 测试用的（docs/build.md 第 3 节）：#expect 的打印在运行时里；这里是测试分配器。

import .mem;

extern fn bs_test_allocator() mem.Allocator;

/// 测试分配器：每个测试结束时查有没有没放的（打出分配处的 .bsl 行，这个测试算失败）、重复释放、释放的大小对不上
pub fn allocator() mem.Allocator {
    return bs_test_allocator();
}

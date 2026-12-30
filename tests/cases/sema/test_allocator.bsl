// 测试块里缺分配器：说测试用的那个
// #test
import std.core.collections.{RawList};

test "deinit 没给分配器" {
    var xs: RawList(u8) = .{};
    defer xs.deinit(); // #error(S010): 'testing.allocator()' in a test, it finds leaks
    try #expect(xs.items.len == 0);
}

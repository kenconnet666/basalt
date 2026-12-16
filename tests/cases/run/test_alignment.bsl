// #test
// #exit: 1
// #output: leak: 1 block (33 bytes) not freed
// #output: FAIL 高对齐泄漏
// #output: panic: aligned panic
// #output: FAIL 高对齐异常清理
// #output: panic: freeing with alignment 16, but the block requires 64
// #output: FAIL 释放对齐不符
// #output: ok   高对齐正常释放
// #output: 1 passed, 3 failed
import std.core.testing;

fn block() anyerror![*]u8 {
    const p = testing.allocator().alloc(33, 64) orelse return error.out_of_memory;
    #expect(#int_from_ptr(p) % 64 == 0) catch |err| return err;
    return p;
}

test "高对齐泄漏" {
    _ = block() catch |err| return err;
}

test "高对齐异常清理" {
    _ = block() catch |err| return err;
    #panic("aligned panic");
}

test "释放对齐不符" {
    const p = block() catch |err| return err;
    testing.allocator().free(p, 33, 16);
}

test "高对齐正常释放" {
    const p = block() catch |err| return err;
    testing.allocator().free(p, 33, 64);
}

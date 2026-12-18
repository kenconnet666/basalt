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

fn block() ![*]u8 {
    const p = testing.allocator().alloc(33, 64);
    if (p == null) return error.out_of_memory;
    try #expect(#int_from_ptr(p) % 64 == 0);
    return p;
}

test "高对齐泄漏" {
    _ = try block();
}

test "高对齐异常清理" {
    _ = try block();
    #panic("aligned panic");
}

test "释放对齐不符" {
    const p = try block();
    testing.allocator().free(p, 33, 16);
}

test "高对齐正常释放" {
    const p = try block();
    testing.allocator().free(p, 33, 64);
}
// #not: wasm32（wasm 上测试里的 panic 接不住：要切栈，以后用 wasm 的异常处理；放在最后：上面的行号不变）

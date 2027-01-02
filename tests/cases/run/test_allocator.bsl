// #test
// #not: wasm32（wasm32-wasip1 没有线程）
// #args: --test-threads=1
// #exit: 1
// #output: ok   记录扩容、乱序释放和容量溢出
// #output: ok   线程之间交还同一批块
// #output: leak: 12 blocks (78 bytes) not freed
// #output: … and 2 more
// #output: FAIL 泄漏报告只列十项
// #output: panic: freeing 7 bytes, but the block has 9 (free with the size it was allocated with)
// #output: FAIL 错误大小
// #output: panic: freed twice: 9 bytes allocated at
// #output: FAIL 重复释放
// #output: panic: freeing a pointer 3 bytes into a block of 10 bytes allocated at
// #output: FAIL 留着的是缓冲里的一段，缓冲先放了
// #output: panic: freeing memory this allocator never gave out (a literal, a local variable, another allocator's)
// #output: FAIL 放的是字面量
// #output: ok   异常后仍可正常分配
// #output: 3 passed, 5 failed
import std.core.mem;
import std.core.testing;
import std.thread;

test "记录扩容、乱序释放和容量溢出" {
    const a = testing.allocator();
    var blocks: [193][*]u8 = undefined;
    for *p, i in &blocks, [0..) {
        p.* = a.alloc(i + 1, 32) ?? return error.out_of_memory;
        p.*[i] = 1;
    }
    for i in [0..blocks.len) {
        const k = (i * 67) % blocks.len;
        try #expect(blocks[k][k] == 1);
        a.free(blocks[k], k + 1, 32);
    }
    try #expect_error(error.out_of_memory, mem.try_alloc(a, u64, ~(0 as usize)));
}

fn exchange(a: mem.Allocator, old: []u8) []u8 {
    mem.free(a, old);
    return mem.dupe(a, u8, "worker");
}

test "线程之间交还同一批块" {
    const a = testing.allocator();
    const old = mem.dupe(a, u8, "origin");
    var t = try thread.spawn(mem.c_allocator(), .{}, exchange, .{ a, old });
    const back = t.join();
    defer mem.free(a, back);
    try #expect(back == "worker");
}

test "泄漏报告只列十项" {
    for n in [1..13) { _ = mem.alloc(testing.allocator(), u8, n); }
}

test "错误大小" {
    const a = testing.allocator();
    const p = a.alloc(9, 8);
    if (p == null) return error.out_of_memory;
    a.free(p, 7, 8);
}

test "重复释放" {
    const a = testing.allocator();
    const p = a.alloc(9, 8);
    if (p == null) return error.out_of_memory;
    a.free(p, 9, 8);
    a.free(p, 9, 8);
}

@allow(.freed) test "留着的是缓冲里的一段，缓冲先放了" { // 说得出是哪一块、在哪要的、在哪放的
    const a = testing.allocator();
    const buf = mem.dupe(a, u8, "key=value!");
    const key = buf[3..5];
    for _ in [0..30) { mem.free(a, mem.alloc(a, u8, 64)); }
    mem.free(a, buf);
    mem.free(a, key);
}

@allow(.freed) test "放的是字面量" {
    mem.free(testing.allocator(), "apple");
}

test "异常后仍可正常分配" {
    const a = testing.allocator();
    const p = mem.alloc(a, u8, 42);
    mem.free(a, p);
}

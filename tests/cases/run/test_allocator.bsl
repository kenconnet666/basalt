// #test
// #args: --test-threads=1
// #exit: 1
// #output: ok   记录扩容、乱序释放和容量溢出
// #output: ok   线程之间交还同一批块
// #output: leak: 12 blocks (78 bytes) not freed
// #output: … and 2 more
// #output: FAIL 泄漏报告只列十项
// #output: panic: freeing 7 bytes, but the block has 9 (free with the size it was allocated with)
// #output: FAIL 错误大小
// #output: panic: freeing memory this allocator doesn't own (freed twice, or allocated by another allocator)
// #output: FAIL 重复释放
// #output: ok   异常后仍可正常分配
// #output: 3 passed, 3 failed
import std.core.mem;
import std.core.testing;
import std.thread;

test "记录扩容、乱序释放和容量溢出" {
    const a = testing.allocator();
    var blocks: [193][*]u8 = undefined;
    for *p, i in &blocks, [0..) {
        p.* = a.alloc(i + 1, 32) orelse return error.out_of_memory;
        p.*[i] = 1;
    }
    for i in [0..blocks.len) {
        const k = (i * 67) % blocks.len;
        #expect(blocks[k][k] == 1) catch |err| return err;
        a.free(blocks[k], k + 1, 32);
    }
    #expect_error(error.out_of_memory, mem.alloc(a, u64, ~(0 as usize))) catch |err| return err;
}

fn exchange(a: mem.Allocator, old: []u8) []u8 {
    mem.free(a, old);
    return mem.dupe(a, u8, "worker").!;
}

test "线程之间交还同一批块" {
    const a = testing.allocator();
    const old = mem.dupe(a, u8, "origin") catch |err| return err;
    var t = thread.spawn(mem.c_allocator(), .{}, exchange, .{ a, old }) catch |err| return err;
    const back = t.join();
    #expect(back == "worker") catch |err| { mem.free(a, back); return err; };
    mem.free(a, back);
}

test "泄漏报告只列十项" {
    for n in [1..13) { _ = mem.alloc(testing.allocator(), u8, n) catch |err| return err; }
}

test "错误大小" {
    const a = testing.allocator();
    const p = a.alloc(9, 8) orelse return error.out_of_memory;
    a.free(p, 7, 8);
}

test "重复释放" {
    const a = testing.allocator();
    const p = a.alloc(9, 8) orelse return error.out_of_memory;
    a.free(p, 9, 8);
    a.free(p, 9, 8);
}

test "异常后仍可正常分配" {
    const a = testing.allocator();
    const p = mem.alloc(a, u8, 42) catch |err| return err;
    mem.free(a, p);
}

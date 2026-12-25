// 测试 panic 了：跳过清理，它起的线程还在用测试分配器——不把整个测试进程带崩，后面的测试照跑，看得到是哪个没过
// （2026-12-25：界面库的测试没过时后台线程报“out of memory”，整个进程没了、不知道是哪一个）
// #test
// #not: wasm32（wasm32-wasip1 没有线程）
// #args: --test-threads=1
// #exit: 1
// #output: FAIL 半路 panic，线程还在跑
// #output: ok   后面的照常
// #output: 1 passed, 1 failed
import std.core.mem;
import std.core.testing;
import std.thread;

var held: ?[]u8 = null;

fn work(a: mem.Allocator, first: []u8) void {
    for _ in [0..40) {
        const p = mem.alloc(a, u8, 16);
        p[0] = first[0]; // 测试 panic 以前要的：没被收走
        thread.sleep(.from_ms(1));
        mem.free(a, p);
    }
    mem.free(a, first);
    held = mem.dupe(mem.c_allocator(), u8, "done");
}

test "半路 panic，线程还在跑" {
    const a = testing.allocator();
    const first = mem.dupe(a, u8, "x");
    @allow(.deinit) // 故意不等它
    const stray = try thread.spawn(mem.c_allocator(), .{}, work, .{ a, first });
    _ = &stray;
    #panic("stopped halfway");
}

test "后面的照常" {
    for _ in [0..400) {
        if (held != null) break;
        thread.sleep(.from_ms(5));
    }
    const said = held ?? return error.timed_out;
    defer mem.free(mem.c_allocator(), said);
    try #expect(said == "done");
    const p = mem.alloc(testing.allocator(), u8, 42);
    mem.free(testing.allocator(), p);
}

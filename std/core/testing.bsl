// 测试用的（docs/build.md 第 3 节）：测试分配器的状态由 std.diag.runtime.test_alloc 管理，运行器在 std.diag.runner
// （测试构建自动读进来）。别的模块在文件末尾给测试用的 import 它：这里只 import mem，不带出别的

import builtin;
import std.core.mem;

extern fn bs_test_alloc_state() *anyopaque;
extern fn bs_test_alloc(state: *anyopaque, size: usize, align: usize) ?[*]u8;
extern fn bs_test_alloc_ended(state: *anyopaque) bool;
extern fn bs_test_resize(state: *anyopaque, p: [*]u8, old: usize, new: usize, align: usize) bool;
extern fn bs_test_free(state: *anyopaque, p: [*]u8, size: usize, align: usize) void;

// 运行时的调试分配器：这个值的地址就是运行时里的那份状态（每个测试一份）
const TestAllocator = struct {
    pub fn alloc(self: *TestAllocator, size: usize, align: usize) ?[*]u8 {
        if (bs_test_alloc(self as *anyopaque, size, align)) |p| return p;
        if (bs_test_alloc_ended(self as *anyopaque))
            #panic("a thread is still using this test's allocator after the test ended: join it before the test returns");
        return null;
    }
    pub fn resize(self: *TestAllocator, p: [*]u8, old: usize, new: usize, align: usize) bool {
        return bs_test_resize(self as *anyopaque, p, old, new, align);
    }
    pub fn free(self: *TestAllocator, p: [*]u8, size: usize, align: usize) void {
        bs_test_free(self as *anyopaque, p, size, align);
    }
};

// 测试分配器：这个测试结束时查有没有没放的（打出分配处的 .bsl 行，这个测试算失败）、重复释放、释放的大小或对齐与分配时不符。
// 拿的时候记下当时正在跑的测试：交给测试里起的线程用，也算在这个测试上
pub fn allocator() mem.Allocator {
    const state = bs_test_alloc_state() as *TestAllocator;
    return state as mem.Allocator;
}

test "测试的分配器：随机要、随机还，每块都认得；要来的、还回去的都填了记号" {
    const a = allocator();
    var live: [600]?[]u8 = #zero([600]?[]u8);
    defer for x in live { if (x) |s| mem.free(a, s); };
    var seed: u32 = 1;
    for round in [0 as u32 .. 20000) {
        seed = seed *% 1664525 +% 1013904223;
        const i = (seed >> 8) % live.len;
        if (live[i]) |s| {
            try #expect(s[0] == #trunc(u8, i)); // 没和别的块弄混
            mem.free(a, s);
            live[i] = null;
        } else {
            const s = mem.alloc(a, u8, 1 + (seed >> 20) % 200);
            if (builtin.mode == .debug) try #expect(s[^1] == 0xAA);
            s[0] = #trunc(u8, i);
            live[i] = s;
        }
        _ = round;
    }
}

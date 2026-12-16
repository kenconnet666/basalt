// #test
// #output: 130 passed, 0 failed
// 每行是一轮独立的测试。跨过两次状态页的边界，旧接口不能给新测试记账。
extern fn bs_test_alloc_state() *anyopaque;
extern fn bs_test_alloc(state: *anyopaque, size: usize, align: usize) ?[*]u8;
extern fn bs_test_free(state: *anyopaque, p: [*]u8, size: usize, align: usize) void;

var previous: ?*anyopaque = null;
const rounds = #zero([130]u8);

@tag(.serial)
test "关闭的测试状态不会被复用" for (rounds) |round| {
    _ = round;
    const state = bs_test_alloc_state();
    #expect(bs_test_alloc_state() == state) catch |err| return err;
    if (previous) |old| {
        #expect(old != state) catch |err| return err;
        #expect(bs_test_alloc(old, 7, 8) == null) catch |err| return err;
    }
    const p = bs_test_alloc(state, 7, 8) orelse return error.out_of_memory;
    bs_test_free(state, p, 7, 8);
    previous = state;
}

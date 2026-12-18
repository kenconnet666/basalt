// #release
// #not: wasm32（wasm 上没有调用栈、栈的保护页）
// #output: stack pages ok
// 栈的交接块、向上对齐、保护页是三次独立的加法，算不下的要不到；大小取整到页。Windows 上按需提交：一开始只有最上面那段能写。
import std.core.co;
import std.io;

extern fn bs_stack_alloc(out: *co.Stack, size: usize, top: usize) bool;
extern fn bs_stack_free(s: *const co.Stack) void;

fn noop() void {}

pub fn main() !void {
    const max = ~(0 as usize);
    for request in ([_]usize{ 0, max, max - 4095, max >> 1 }) {
        var s: co.Stack = undefined;
        if (bs_stack_alloc(&s, request, 1)) {
            bs_stack_free(&s);
            return error.bad_size;
        }
    }
    if (co.spawn(.{ .stack_size = max }, noop, .{})) |value| {
        var unexpected = value;
        unexpected.deinit();
        return error.wrapped_size;
    } else |e| (try #expect(e == error.out_of_memory));

    var first: co.Stack = undefined;
    if (!bs_stack_alloc(&first, 1, 1)) return error.no_page;
    defer bs_stack_free(&first);
    const page = first.size;
    try #expect(page > 1 and #int_from_ptr(first.lo) % page == 0);
    var tight: co.Stack = undefined;
    try #expect(!bs_stack_alloc(&tight, page, page + 1)); // 先要能写的比整块还大
    var s: co.Stack = undefined;
    if (!bs_stack_alloc(&s, page + 1, page + 1)) return error.no_stack;
    defer bs_stack_free(&s);
    const top = #int_from_ptr(s.lo) + s.size;
    try #expect(s.size == 2 * page and #int_from_ptr(s.lo) % page == 0);
    try #expect(#int_from_ptr(s.limit) >= #int_from_ptr(s.lo) and top - #int_from_ptr(s.limit) >= page + 1);
    try #expect(#int_from_ptr(s.base) < #int_from_ptr(s.lo));
    s.limit[0] = 17;
    s.lo[s.size - 1] = 29;
    try #expect(s.limit[0] == 17 and s.lo[s.size - 1] == 29);
    io.println("stack pages ok");
}

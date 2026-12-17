// #release
// 先归还再取栈，保护页仍然不能写。
// #exit: 102
// #output: crash:
extern fn bs_stack_alloc(size: *usize) ?[*]u8;

extern fn bs_stack_free(lo: [*]u8, size: usize) void;

pub fn main() !void {
    var size: usize = 65536;
    const first = bs_stack_alloc(&size);
    if (first == null) return error.no_stack;
    bs_stack_free(first, size);
    const lo = bs_stack_alloc(&size);
    if (lo == null) return error.no_stack;
    const guard = #ptr_from_int(*volatile u8, #int_from_ptr(lo) - 1);
    guard.* = 1;
    return error.guard_is_writable;
}

// 独立测试进程写入可用区前的保护页，必须触发崩溃报告，不能继续执行。
// #exit: 102
// #output: crash:
extern fn bs_stack_alloc(size: *usize) ?[*]u8;

pub fn main() anyerror!void {
    var size: usize = 65536;
    const lo = bs_stack_alloc(&size) orelse return error.no_stack;
    const guard = #ptr_from_int(*volatile u8, #int_from_ptr(lo) - 1);
    guard.* = 1;
    return error.guard_is_writable;
}

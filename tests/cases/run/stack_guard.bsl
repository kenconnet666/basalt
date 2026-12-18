// #release
// #not: wasm32（wasm 上没有调用栈、栈的保护页）
// 先归还再取栈，保护页仍然不能写（Windows 上能用的那段下面只保留不提交，碰到也是崩）。
// #exit: 102
// #output: crash:
import std.core.co;

extern fn bs_stack_alloc(out: *co.Stack, size: usize, top: usize) bool;
extern fn bs_stack_free(s: *const co.Stack) void;

pub fn main() !void {
    var first: co.Stack = undefined;
    if (!bs_stack_alloc(&first, 65536, 1)) return error.no_stack;
    bs_stack_free(&first);
    var s: co.Stack = undefined;
    if (!bs_stack_alloc(&s, 65536, 1)) return error.no_stack;
    const guard = #ptr_from_int(*volatile u8, #int_from_ptr(s.lo) - 1);
    guard.* = 1;
    return error.guard_is_writable;
}

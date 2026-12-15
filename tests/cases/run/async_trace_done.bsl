// 完成的任务尚未释放，恢复函数已清空。沿销毁槽查回函数，32 位上该槽也在偏移 8。
// #output: async stack (the tasks awaiting this one):
// #output: #0 async_trace_done.completed
import std.core.co;

extern fn bs_print_async_stack(cur: ?*anyopaque) void;

async fn completed() co.Task(u32) {
    return 42;
}

pub fn main() void {
    var t = completed();
    defer t.deinit();
    #coro_resume(t.handle);
    if (!#coro_done(t.handle)) #panic("task did not complete");
    bs_print_async_stack(t.handle);
}

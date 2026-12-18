// Windows 上协程最底下那层（context.windows-*.bsl 的 bs_ctx_start）的 SEH 处理：x64 和 ARM64 一样，放一份（同一个文件夹，pub 的直接看得见）；
// 别的目标上没人引用，不生成、不链接
extern fn UnhandledExceptionFilter(pointers: *const [2]?*anyopaque) i32;

const continue_search = 1; // ExceptionContinueSearch
const unwinding = 0x6; // EXCEPTION_UNWINDING | EXCEPTION_EXIT_UNWIND

// bs_ctx_start 的 SEH 处理：找处理时交给顶层的过滤器（它报崩溃），展开时不管。rec 是 EXCEPTION_RECORD（第二个字是 ExceptionFlags）
pub fn ctx_handler(rec: *anyopaque, frame: ?*anyopaque, ctx: ?*anyopaque, dispatch: ?*anyopaque) i32 {
    _ = frame;
    _ = dispatch;
    if ((rec as [*]const u32)[1] & unwinding != 0) return continue_search;
    const pointers = [2]?*anyopaque{ rec, ctx };
    _ = UnhandledExceptionFilter(&pointers);
    return continue_search;
}

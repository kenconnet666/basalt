// std.diag（std.md 第 0.3 节）：日志（log）、测试的标签（test_tags）；测试的运行器、基准、模糊测试（runner、bench、fuzz）
// 由编译器在测试 / 基准 / 模糊测试的构建里读进来

import std.core.fmt;
import std.core.mem;
pub import std.core.fmt.{why, Why}; // 刚接住的错误写成一句话：$"can't load it: {diag.why(e)}"
pub import .log;
pub import .safe_point; // 热重载：程序自己定什么时候装补丁
pub import .testing.test_tags;
pub import .sym;
pub import .minidump;
pub import .debugger;
pub import .debugger.cli as debugger_cli;

extern fn bs_error_about(text: [*]const u8, n: usize) void;
extern fn bs_error_said(out: [*]u8, room: usize) usize;
extern fn bs_error_forget() void;

/// 给正要交出去的错误附一句话：哪个文件、数据库自己的说明。写在 return error.x 前面，或者 errdefer 里（最里面的那一层说了算，最多留 200 个字节），
/// main 带着这个错误退出、.! 落空时和错误名一起打出来：error.unique_violation: 'UNIQUE constraint failed: accounts.name'
///     errdefer diag.error_about(self.error_message());
pub fn error_about(text: []const u8) void {
    bs_error_about(text.ptr, text.len);
}

/// 交出一个错误，带着一句话：return diag.fail(error.bad_header, $"line {n}: expected 'p cnf'");
/// 接住一个、添上几个字再交出去也是它：load(x) catch |e| return diag.fail(e, $"line {n}: {diag.why(e).words()}")
/// 同先 error_about 再 return error.x，少写一个缓冲；哪里都能接：x ?? return diag.fail(…)、f() catch return diag.fail(…)
@also_called("error_with", "errorf", "bail", "with_message", "with_context", "new_error")
pub fn fail(e: $E, said: fmt.Interp) E {
    if (comptime #type_kind(E) != .error_set)
        #compile_error("the first argument is the error: diag.fail(error.bad_header, $\"…\")");
    const text = fmt.alloc_print(mem.c_allocator(), said); // 出错的路上：不在乎这一次分配
    bs_error_forget(); // 里层说过的（拼进 said 里了，或者不要了）：这句说的才是现在交出去的这个
    error_about(text);
    mem.free(mem.c_allocator(), text);
    return e;
}

/// 刚接住的错误附着的那句话，抄进 buf；没有是空的。接住以后马上问：再出别的错就换掉了
pub fn error_said(buf: []u8) []const u8 {
    return buf[0..bs_error_said(buf.ptr, buf.len)];
}

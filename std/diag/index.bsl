// std.diag（std.md 第 0.3 节）：日志（log）、测试的标签（test_tags）；测试的运行器、基准、模糊测试（runner、bench、fuzz）
// 由编译器在测试 / 基准 / 模糊测试的构建里读进来

pub import .log;
pub import .safe_point; // 热重载：程序自己定什么时候装补丁
pub import .testing.test_tags;
pub import .sym;
pub import .minidump;
pub import .debugger;
pub import .debugger.cli as debugger_cli;

extern fn bs_error_about(text: [*]const u8, n: usize) void;
extern fn bs_error_said(out: [*]u8, room: usize) usize;

/// 给正要交出去的错误附一句话：哪个文件、数据库自己的说明。写在 return error.x 前面，或者 errdefer 里（最里面的那一层说了算，最多留 200 个字节），
/// main 带着这个错误退出、.! 落空时和错误名一起打出来：error.unique_violation: 'UNIQUE constraint failed: accounts.name'
///     errdefer diag.error_about(self.error_message());
pub fn error_about(text: []const u8) void {
    bs_error_about(text.ptr, text.len);
}

/// 刚接住的错误附着的那句话，抄进 buf；没有是空的。接住以后马上问：再出别的错就换掉了
pub fn error_said(buf: []u8) []const u8 {
    return buf[0..bs_error_said(buf.ptr, buf.len)];
}

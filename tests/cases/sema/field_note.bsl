// 填库里的结构体，值的类型对不上：报在值上，注解指到那个字段的声明（带它的说明）；自己文件里的不指
import std.http;

const Own = struct { wait: u32 = 0 }; // 等多久

pub fn main() void {
    _ = http.FetchOptions{ .timeout = 30 }; // #error(S002): expected Duration, found integer literal
    _ = Own{ .wait = "3" }; // #error(S002): expected u32, found []const u8
}

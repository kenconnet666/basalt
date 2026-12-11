// 调试信息测试用（tests/debug/debug.py）：io.print 是贴进来的 inline fn，调试信息记成内联到调用处；
// 它后面的行在行表里照样是自己的行（以前贴进来的代码换了文件，PDB 的读取跳过了调用方后面的行）
import std.core.io;

pub fn main() void {
    var xs = [_]u32{ 1, 2, 3 };
    for (&xs) |*x| x.* += 1;
    io.print($"first {xs[0]}\n");
    var total: u32 = 0;
    total += xs[1];
    io.print($"total {total}\n");
}

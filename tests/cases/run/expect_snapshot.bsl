// #expect_snapshot（docs/build.md 第 3 节）：值写成文字和 __snapshots__/expect_snapshot/<测试名>-<第几个>.txt 比；
// 快照文件随用例提交（basalt test --bless 写的）
// #test
// #stage0: skip C++ 版的第 0 级没有 #expect_snapshot
// #output: 1 passed, 0 failed
import std.core.mem;
import std.core.fmt;

test "表格" {
    const a = mem.c_allocator();
    const s = fmt.alloc_print(a, $"name  qty\npen   {3}\nink   {12}").!;
    defer mem.free(a, s);
    try #expect_snapshot(s);
    try #expect_snapshot(42 * 2);
}

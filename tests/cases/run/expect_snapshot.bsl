// #expect_snapshot（docs/build.md 第 3 节）：值写成文字和 __snapshots__/expect_snapshot/<测试名>-<第几个>.txt 比；
// 快照文件随用例提交（basalt test --bless 写的）
// #test
// #not: android（快照在仓库里，模拟器上只推了程序）
// #output: 1 passed, 0 failed
import std.core.mem;
import std.core.fmt;

test "表格" {
    const a = mem.c_allocator();
    const s = fmt.alloc_print(a, $"name  qty\npen   {3}\nink   {12}").!;
    const failed_with: ?anyerror = finish: {
        #expect_snapshot(s) catch |err| break :finish err;
        #expect_snapshot(42 * 2) catch |err| break :finish err;
        break :finish null;
    };
    mem.free(a, s);
    if (failed_with) |failure| return failure;
}

// #expect_snapshot（docs/build.md 第 3 节）：值写成文字和 __snapshots__/expect_snapshot/<测试名>-<第几个>.txt 比；
// 快照文件随用例提交（basalt test --bless 写的）
// #test
// #not: android（快照在仓库里，模拟器上只推了程序）
// #output: 1 passed, 0 failed
import std.core.mem;
import std.core.fmt;

test "表格" {
    const a = mem.c_allocator();
    const s = fmt.alloc_print(a, $"name  qty\npen   {3}\nink   {12}");
    defer mem.free(a, s);
    try #expect_snapshot(s);
    try #expect_snapshot(42 * 2);
}
// #not: wasm32（WASI 的沙箱只看得到 --dir 给的目录：宿主的绝对路径、往上的 .. 出不去；放在最后：上面的行号不变）

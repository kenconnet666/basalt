// f128 的数学函数调 sqrtl 这类：aarch64 的 Windows 上 long double 是 double，C 运行时没有四精度的、std.crt 也不给（名字和 UCRT 的撞），
// 编译时报错（syntax.md 第 2 节）；#abs 是位运算、照常。x86_64 的 Windows 不链 C 库时 std/crt/libm/quad.bsl 给（用例 run/f128_math）
// #only: aarch64-windows

fn math(q: f128) void {
    _ = #sqrt(q); // #error(S002): on f128 calls the C library's sqrtf128, which Windows' C runtime doesn't have
    _ = #sin(q); // #error(S002): sinf128
    _ = #abs(q);
}

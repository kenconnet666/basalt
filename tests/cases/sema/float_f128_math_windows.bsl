// f128 的数学函数调 C 库的 sqrtf128 这类：Windows 的 C 运行时没有，编译时报错（syntax.md 第 2 节）；#abs 是位运算、照常
// #only: windows
// #stage0: skip C++ 版的第 0 级不认 f128

fn math(q: f128, x: f80) void {
    _ = #sqrt(q); // #error(S002): on f128 calls the C library's sqrtf128, which Windows doesn't have
    _ = #sin(q); // #error(S002): sinf128
    _ = .{ #abs(q), #sqrt(x), #sin(x) };
}

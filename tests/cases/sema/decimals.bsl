// 十进制的检查（syntax.md 第 2 节）：字面量要精确、只隐式转不丢信息的、浮点和十进制不混
// #stage0: skip C++ 版的第 0 级不认 d64 这些

fn f(a: d64, b: d128, i: i64, j: i32, x: f64) void {
    const third: d64 = 1.0 / 3.0; // #error(S007): isn't exact in d64
    const many: d64 = 0.123456789012345678901; // #error(S007): doesn't fit exactly in d64
    _ = a + j; // i32 装得下
    _ = a + b; // 窄的变宽
    _ = a + i; // #error(S008): d64 and i64 don't mix (convert with 'as': not every value of it fits)
    _ = a * x; // #error(S008): don't mix (convert with 'as': floats and decimals don't mix)
    const narrow: d64 = b; // #error(S002): expected d64, found d128
    _ = a & a; // #error(S002): '&' needs integers, found d64
    _ = .{ third, many, narrow };
}

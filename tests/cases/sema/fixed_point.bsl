// 定点的检查（syntax.md 第 2 节）
// #stage0: skip C++ 版的第 0 级没有 #Fixed

const A = #Fixed(f32, 4); // #error(S002): built on an integer type
const B = #Fixed(i8, 8); // #error(S007): takes 0 … 7 fraction bits

fn f(x: #Fixed(i32, 16), n: i32, y: #Fixed(i32, 8)) void {
    const big: #Fixed(i8, 4) = 8.0; // #error(S007): doesn't fit in #Fixed(i8, 4)
    _ = x + n; // #error(S008): don't mix
    _ = x + y; // #error(S008): don't mix
    _ = x % x; // #error(S002): doesn't apply to #Fixed(i32, 16)
    _ = .{ big, A, B };
}

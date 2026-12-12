// for 的区间写错了（两头的类型对不上、不是整数）只报错、不崩（以前检查器报完错还按整数建计数器，断言失败）
pub fn main() void {
    const x: f64 = 3.0;
    const a: u8 = 1;
    const b: i64 = 2;
    for (0..x) |_| {} // #error(S002): a range needs integers, found f64
    for (a..b) |_| {} // #error(S008): signed and unsigned integers don't mix
}

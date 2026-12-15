// 动态切片上下界和实际长度都要保留在出错消息里。
// #exit: 101
// #output: panic: slice [1..5] is out of bounds for length 3
// #output: at tests/cases/run/slice_oob.bsl:6
fn cut(s: []const u8, from: usize, to: usize) []const u8 {
    return s[from..to];
}

pub fn main() void {
    _ = cut("abc", 1, 5);
}

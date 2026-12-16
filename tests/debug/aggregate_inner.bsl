// 由 aggregate.bsl 跨文件调用。中间层的调用点和叶函数的执行行都在本文件里。
extern fn c_shift(x: u64) u64;
extern fn c_cross(x: u64) u64;
@inline(.always)
pub fn leaf(x: u64) u64 {
    const same = c_shift(x);
    const seen = c_cross(same);
    return seen;
}
@inline(.always)
pub fn middle(x: u64) u64 {
    const same = c_shift(x);
    const seen = leaf(same);
    return seen;
}

// 验证贴入函数保留各自的调用位置，在最内层停住后能切回外层。
@inline(.never)
fn stop(n: u32) u32 {
    return n +% 1;
}
@inline(.always)
fn leaf(n: u32) u32 {
    const same = n +% 3;
    return stop(same) +% same;
}
@inline(.always)
fn middle(n: u32) u32 {
    const same = n +% 2;
    return leaf(same) +% same;
}

pub fn main() anyerror!void {
    const same: u32 = 2;
    const result = middle(same);
    if (result +% same != 21) return error.bad;
}

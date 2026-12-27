// 区间不是值
pub fn main() void {
    const r = 0..3; // #error(P001): a range isn't a value: write it where it's used, 'for i in [0..3)' or 'xs[0..3]'
    _ = r;
}

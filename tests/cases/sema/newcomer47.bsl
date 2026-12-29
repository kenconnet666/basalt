// 保龄球小游戏、着色器撞上的（2026-12-28）：&#splat(…) 指着一份只读的；切片末尾带 0 的写法说清楚
const c = 3;

fn sum(xs: []const u8) u32 {
    var n: u32 = 0;
    for x in xs { n += x; }
    return n;
}

pub fn main() void {
    _ = sum(&#splat([12]u8, 10)); // 和 &.{ … } 一样
    _ = sum(&#zero([4]u8));
    const s: []const u8 = "abc";
    _ = s[0..c :0]; // #error(P001): a slice that ends in 0 is made by the call that copies it, 'c.dupe_z(a, xs[0..n])'
}

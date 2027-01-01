// 几个序列并排走，编译期就知道不一样长的：编译时就报，不等跑起来停下（2027-01-01，写转发代理的测试时撞出来的）
fn each(xs: []const u8) usize {
    var n: usize = 0;
    for x, i in xs, [0..3) { n += x + i; } // 切片多长跑起来才知道：照旧运行时查
    return n;
}

pub fn main() void {
    var a = [_]u8{ 1, 2 };
    var b = [_]u8{ 1, 2, 3 };
    for x, y in a, b { _ = x + y; } // #error(S010): different lengths (2 and 3): cut the longer one, 'xs[0..2]'
    for *x, *y in &a, &b { x.* = y.*; } // #error(S010): different lengths (2 and 3)
    for *x, i in &b, [0..2) { x.* = i as u8; } // #error(S010): different lengths (3 and 2)
    for *x, *y, i in &a, b[0..2], [0..) { x.* = y.* + i as u8; }
    for *x, i in &b, [1..4) { x.* = i as u8; }
    _ = each(&a);
}

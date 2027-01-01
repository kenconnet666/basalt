// 类型函数里一个常量的初值报过错：用到它的地方不再连带着报（2026-12-31）
fn Store(comptime n: usize) type {
    const Mask = #Int(.unsigned, n - 3); // #error(S007): '#Int' makes u1
    const Inner = struct { m: Mask };
    return struct {
        mask: Mask = 0,
        inner: Inner,

        fn bit(k: usize) Mask { return 1 as Mask << k; }
    };
}

pub fn main() void {
    var s: Store(3) = undefined;
    s.mask = Store(3).bit(1);
    _ = s.inner;
}

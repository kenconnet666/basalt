// 泛型里写错一处，几个实例报出一样的错：只留第一条，附注写还有几个
const Size = union(enum) { auto, px: f32 };

fn pick(comptime n: usize) usize {
    const s: Size = ._none; // #error(S012): no variant '_none'
    return if (s == .auto) n else 0;
}

pub fn main() void {
    _ = pick(1);
    _ = pick(2);
    _ = pick(3);
}

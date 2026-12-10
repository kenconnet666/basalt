// 泛型的编译期检查（syntax.md 第 12 节）：推不出类型、没给参数就当值用、编译期参数要常量、实例里出错报在出错的地方（带 note）
// #batch: 4
const Box(T: type) = struct {
    value: T,

    pub fn half(self: Self) T {
        return self.value / 2; // #error(S002): '/' needs numbers, found bool
    }
};

pub fn max(a: $T, b: T) T {
    return if (a > b) a else b;
}

fn fill(comptime n: usize) [n]u8 {
    var out: [n]u8 = undefined;
    for (0..n) |i| out[i] = 0;
    return out;
}

fn use(k: usize) void {
    _ = max(3, 7); // #error(S026): can't infer the type of 'a'
    const f = max; // #error(S026): can't be used as a value
    const x: i32 = 5;
    _ = max(3, x); // T 从第二个实参推出来
    _ = f;
    _ = fill(k); // #error(S019): must be a compile-time integer
    var b: Box = .{ .value = 1 }; // #error(S026): 'Box' is generic
    _ = b;
    const bb: Box(bool) = .{ .value = true };
    _ = bb.half();
    _ = max(1 as u8, 2 as i64); // #error(S002): expected u8, found i64
}

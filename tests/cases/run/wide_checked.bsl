// 128 位整数的 #checked_add / sub / mul（自己的后端：Linux 上是成对的两格、结果 ?T 是聚合；Windows 上按内存里的两段；和 LLVM 的结果一样）
// #output: 3 true 12 true -6 true
// #output: 340282366920938463463374607431768211455 true 170141183460469231731687303715884105727 -170141183460469231731687303715884105728
import std.io;

fn add(a: u128, b: u128) ?u128 {
    return #checked_add(a, b);
}

fn sub(a: i128, b: i128) ?i128 {
    return #checked_sub(a, b);
}

fn mul(a: u128, b: u128) ?u128 {
    return #checked_mul(a, b);
}

fn muls(a: i128, b: i128) ?i128 {
    return #checked_mul(a, b);
}

pub fn main() void {
    const max_u: u128 = ~(0 as u128);
    const max_i: i128 = (max_u >> 1) as i128;
    const min_i: i128 = -max_i - 1;
    io.println($"{add(1, 2) ?? 0} {add(max_u, 1) == null} {mul(3, 4) ?? 0} {mul(1 << 64, 1 << 64) == null} {muls(-2, 3) ?? 0} {muls(min_i, -1) == null}");
    io.println($"{add(max_u - 1, 1) ?? 0} {sub(min_i, 1) == null} {muls(max_i, 1) ?? 0} {sub(-max_i, 1) ?? 0}");
}

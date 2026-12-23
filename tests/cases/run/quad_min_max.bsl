// f128 的 #min / #max：f128 是软浮点的目标（mips64、riscv64、loongarch64）上不靠 C 库的 fminimum_numl（老的 glibc、musl 没有），
// 自己拼比较。结果和别的浮点一样：有一个 NaN 取另一个、两个都是才是 NaN，-0 比 +0 小
// #output: 1.5 2.5 2 2 -3 -3
// #output: true true true true true
import std.io;

@inline(.never)
fn lo(a: f128, b: f128) f128 {
    return #min(a, b);
}

@inline(.never)
fn hi(a: f128, b: f128) f128 {
    return #max(a, b);
}

@inline(.never)
fn zero() f128 {
    return 0;
}

pub fn main() void {
    const nan = zero() / zero();
    io.println($"{lo(1.5, 2.5) as f64} {hi(1.5, 2.5) as f64} {lo(nan, 2) as f64} {hi(2, nan) as f64} {lo(-3, nan) as f64} {hi(nan, -3) as f64}");
    const both = lo(nan, nan);
    const down = lo(-zero(), zero());
    const up = hi(-zero(), zero());
    io.println($"{both != both} {1 / down < 0} {1 / lo(zero(), -zero()) < 0} {1 / up > 0} {1 / hi(zero(), -zero()) > 0}");
}

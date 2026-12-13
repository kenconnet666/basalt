// 没定类型的小数常量是精确的有理数（syntax.md 第 2 节，数的类型 ②，同 Go）：常量之间的运算不舍入，落到哪个浮点类型上只舍入一次
// #only: x86_64（f80 是 x87 的；C 的 __float128 也只在 x86 上）
// #output: land 0.1 0.1 0.1 third 0.33333333333333333334 0.3333333333333333333333333333333333
// #output: exact true 10 1000000000000000000000000000000 true true
// #output: once 1.001 0.1 -1e-37
import std.core.io;

const third = 1.0 / 3.0; // 没定类型：精确的 1/3
const huge = 1e400; // f64 装不下也行，落地时装得下就好

pub fn main() void {
    const t128: f128 = 0.1; // 各自最近的那个（不经 f64）
    const t80: f80 = 0.1;
    const t16: f16 = 0.1;
    io.println($"land {t128} {t80} {t16} third {third as f80} {third as f128}");
    const exact = 0.1 + 0.2 == 0.3; // 常量之间精确地算
    const ten: f64 = huge / 1e399;
    const big = 1e30 as i128; // 精确的 10^30（经 f64 是 1000000000000000019884624838656）
    io.println($"exact {exact} {ten} {big} {(1 << 100) > (1 << 99)} {1e400 > 1e399}");
    // 1 + 2^-11 是 f16 里 1 和下一个数正中间；比它大一点点的经 f64 先舍成正中间、再取偶成 1，直接舍入是下一个数
    const h: f16 = 1.00048828125000000000000000001;
    const small: f128 = -1e-37;
    io.println($"once {h} {(0.3 - 0.2) as f32} {small}");
}

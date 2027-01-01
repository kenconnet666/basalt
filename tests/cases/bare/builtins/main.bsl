// LLVM 在 Cortex-M 上调的运行时函数（std/cortex_m/builtins.bsl，syntax.md 第 19.3 节）：M0 的 32 位除法（__aeabi_uidiv）、
// 64 位的除法和余数（@naked 的 __aeabi_uldivmod）、M0 上 64 位的乘和移位、clz，M0 / M3 的 f32、M4F 的 f64（软浮点）和转换。
// 值都经 #black_box 从运行时来（不让编译器先算好）；对的结果是在宿主上算的
// #targets: thumbv6m-none, thumbv7m-none, thumbv7em-none
// #release
// #output: div32 ok
// #output: div64 ok
// #output: mul64 ok
// #output: bits ok
// #output: f32 ok
// #output: f64 ok
// #output: convert ok
// #output: fma ok
import std.cortex_m;

fn say(what: []const u8, ok: bool) void {
    cortex_m.semihosting.print(what);
    cortex_m.semihosting.println(if (ok) " ok" else " wrong");
}

pub fn main() void {
    // 32 位：M0 上 / 和 % 是 __aeabi_uidiv、__aeabi_idivmod
    const a: u32 = #black_box(4_000_000_007);
    const b: u32 = #black_box(97);
    const c: i32 = #black_box(-1_000_000_007);
    const d: i32 = #black_box(13);
    say("div32", a / b == 41_237_113 and a % b == 46 and c / d == -76_923_077 and c % d == -6);

    // 64 位：__aeabi_uldivmod / __aeabi_ldivmod（商在 r1:r0、余数在 r3:r2）
    const n: u64 = #black_box(0xFEDC_BA98_7654_3210);
    const m: u64 = #black_box(0x1_2345_6789);
    const sn: i64 = #black_box(-9_000_000_000_000_000_007);
    const sm: i64 = #black_box(1_000_003);
    say("div64", n / m == 3_758_096_384 and n % m == 2_522_100_240 and sn / sm == -8_999_973_000_080 and sn % sm == -999_767);

    // 64 位的乘、按变量移位（M0：__aeabi_lmul、__aeabi_llsl / llsr / lasr）
    const k: u32 = #black_box(37);
    say("mul64", n *% m == 0xCCCC_CCCC_E183_3A90 and (n << (k as u6)) == 0xCA86_4200_0000_0000 and (n >> (k as u6)) == 0x7F6_E5D4 and (sn >> (k as u6)) == -65_483_619);

    // clz / ctz / popcount（M0 没有 clz：__clzsi2）
    const x: u32 = #black_box(0x0001_2340);
    say("bits", #clz(x) == 15 and #ctz(x) == 6 and #pop_count(x) == 5 and #clz(n >> 40) == 40);

    // f32：M0、M3 是软浮点（__aeabi_fadd 这些），M4F 是硬件的——结果一样
    const f: f32 = #black_box(1.5);
    const g: f32 = #black_box(-0.1);
    say("f32", f + g == 1.4 and f * g == -0.15 and f / g == -15.0 and g < f and !(f < g) and f - g == 1.6);

    // f64：除了 M33 都是软浮点（M4F 只有单精度）
    const p: f64 = #black_box(3.141592653589793);
    const q: f64 = #black_box(2.718281828459045);
    say("f64", p * q == 8.539734222673566 and p / q == 1.1557273497909217 and p + q == 5.859874482048838 and q - p == -0.423310825130748 and q < p);

    // 转换：f32 ↔ f64、浮点 ↔ 整数（向 0 截断）
    const big: i64 = #black_box(-123_456_789_012);
    say("convert", (p as f32) == 3.1415927 and ((f as f64) == 1.5) and (q as i32) == 2 and ((-p) as i64) == -3 and (big as f64) == -123456789012.0 and (n as f64) == 1.8364758544493064e19 and ((1.0e10 as f64) as u64) == 10_000_000_000);

    // #fma：只有 M4F 以上有这条指令（而且只管单精度），别的是软件算的，照样只舍一次
    const one: f32 = #black_box(1.0 + 1.0 / 4096.0);
    const near: f64 = #black_box(1.0 + 1.0 / 1073741824.0);
    say("fma", #fma(one, -one, 1.0) == -(1.0 / 2048.0 + 1.0 / 16777216.0)
        and #fma(near, -near, 1.0) == -(1.0 / 536870912.0 + 1.0 / 1152921504606846976.0));
}

// 128 位以上有符号的：查溢出的乘（除完 2 的幂再乘回来）。LLVM 在 32 位的 ARM 上把它拆错过，-125 × 8 也说溢出（2026-12-31）
// #release
// #output: -1000 -1000 1000 -1000 -1000 true true
import std.io;
const I200 = #Int(.signed, 200);
const I1000 = #Int(.signed, 1000);

@inline(.never)
fn back200(a: I200) I200 { return a / 8 * 8; }
@inline(.never)
fn back1000(a: I1000) I1000 { return a / 8 * 8; }
@inline(.never)
fn times(a: I200) I200 { return a * 8; }
@inline(.never)
fn fits(a: I200, b: I200) bool { return #checked_mul(a / 8, b) != null; }

pub fn main() void {
    const top: I200 = 1 << 198;
    io.println($"{back200(-1003)} {back1000(-1000)} {back1000(1003)} {times(-125)} {back200(-1000)} {fits(-1000, 8)} {!fits(top, 64)}");
}

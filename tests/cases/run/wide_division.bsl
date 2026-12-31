// 128 位以上的除法、取余（运行时 64 位一段地除，llvm/ops.bsl 的 divide）：商 × 除数 + 余数是被除数、余数的符号同被除数；
// 位数不是 64 的倍数的、除以常量和 2 的幂的、最小值除以 -1，和编译期算的一样
// #output: u192 0 u200 0 i256 0 i129 0 u512 0 i1000 0
// #output: 0 0 true 11579208923731619542357098500868790785326998466564056403945758400791312963993 5
// #output: -57896044618658097711785492504343953926634992332820282019728792003956564819968 0 -7 1
import std.io;

fn check(T: type) u32 {
    var s: u64 = 0x1234567887654321;
    const next: Fn() u64 = || => {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        return switch (s >> 61) { 0 => 0, 1 => ~(0 as u64), else => s *% 0x9e37_79b9_7f4a_7c15 };
    };
    const signed = (0 as T) -% 1 < 0;
    var bad: u32 = 0;
    for i in [0 as u32..3000) {
        var a: T = 0;
        var b: T = 0;
        for _ in [0..(#bits(T) + 63) / 64) { a = (a << 32 << 32) | #trunc(T, next() as u1088); b = (b << 32 << 32) | #trunc(T, next() as u1088); }
        a >>= (i % #bits(T)) as #TypeOf(#ctz(a));
        b >>= (i * 7 % #bits(T)) as #TypeOf(#ctz(a));
        if (b == 0) b = 3;
        const q = a / b;
        const r = a % b;
        const size = if (r < 0) 0 -% r else r;
        const most = if (b < 0) 0 -% b else b;
        if (q *% b +% r != a or (size >= most and most > 0) or (signed and r != 0 and (r < 0) != (a < 0))) bad += 1;
        if (a / 10 * 10 + a % 10 != a or a / 8 * 8 + a % 8 != a) bad += 1; // 常量、2 的幂
    }
    return bad;
}

@inline(.never)
fn over(T: type, a: T, b: T) T { return a / b; }
@inline(.never)
fn rest(T: type, a: T, b: T) T { return a % b; }

pub fn main() void {
    io.println($"u192 {check(u192)} u200 {check(#Int(.unsigned, 200))} i256 {check(i256)} i129 {check(#Int(.signed, 129))} u512 {check(u512)} i1000 {check(#Int(.signed, 1000))}");
    const big: u256 = 115792089237316195423570985008687907853269984665640564039457584007913129639935;
    const same = comptime ((big / 987654321987654321987654321) as u256);
    io.println($"{over(u256, 5, big)} {over(u256, 0, 7)} {over(u256, big, 987654321987654321987654321) == same} {over(u256, big, 10)} {rest(u256, big, 10)}");
    const low: i256 = -57896044618658097711785492504343953926634992332820282019728792003956564819968;
    io.println($"{over(i256, low, -1)} {rest(i256, low, -1)} {over(i256, -22, 3)} {rest(i256, 22, -3)}");
}

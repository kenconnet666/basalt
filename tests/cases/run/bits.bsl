// 位操作的内建（syntax.md 第 11 节）：#deposit_bits / #extract_bits（pdep / pext）、#bitmask（bool 向量 → 整数，每个分量一位）；
// 编译期算的和运行时的一样。rope 的块用它们：第 n 个置位在哪、按字节比较出的位图
// #output: deposit 0x80a nth 5 11 none
// #output: extract 0xd back true
// #output: mask 0x9 14 0x8001 bytes 0x20000004
// #output: comptime 0x80a 0xd 0x9 true
// #release
import std.io;

// m 里第 n 个（从 0 数）置位的位置；不够时 64
fn nth_set(m: u64, n: u32) u32 {
    if (n >= #pop_count(m)) return 64;
    return #ctz(#deposit_bits((1 as u64) << n, m));
}

const F4 = #Vector(4, f32);
const B32 = #Vector(32, u8);

fn bitmask_of(v: F4) u4 {
    return #bitmask(v > 1.0);
}

pub fn main() void {
    var m: u64 = 0b1000_0010_1010;
    _ = &m;
    const d = #deposit_bits(0b1011 as u64, m); // 低四位 1011 依次放进 m 的置位（1、3、5、11）：1→1、1→3、0→5、1→11
    io.println($"deposit 0x{d:x} nth {nth_set(m, 2)} {nth_set(m, 3)} {if (nth_set(m, 4) == 64) "none" else "?"}");
    const e = #extract_bits(0b1000_0010_0010 as u32, 0b1000_0010_1010); // m 的置位处（1、3、5、11）上是 1、0、1、1 → 收到低位 0b1101
    const back = #extract_bits(d, m) == 0b1011;
    io.println($"extract 0x{e:x} back {back}");

    const v = F4{ 2, 0, -1, 3 };
    const wide = #Vector(16, i32){ 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 9 };
    var text: [32]u8 = undefined;
    for *c, i in &text, [0..) { c.* = if (i == 2 or i == 29) '\n' else 'a'; }
    const nl = #bitmask(#load(B32, text[0..]) == #splat(B32, '\n')); // 一次比 32 个字节，换行的位置成位图
    io.println($"mask 0x{bitmask_of(v):x} {#pop_count(#bitmask(wide == #splat(#Vector(16, i32), 0)))} 0x{#bitmask(wide != #splat(#Vector(16, i32), 0)):x} bytes 0x{nl:x}");

    const cd = comptime #deposit_bits(0b1011 as u64, 0b1000_0010_1010);
    const ce = comptime #extract_bits(0b1000_0010_0010 as u32, 0b1000_0010_1010);
    const cm = comptime #bitmask(F4{ 2, 0, -1, 3 } > #splat(F4, 1.0));
    io.println($"comptime 0x{cd:x} 0x{ce:x} 0x{cm:x} {cd == d and ce == e}");
}

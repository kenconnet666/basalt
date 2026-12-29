// CRC32（IEEE 802.3：zlib、gzip、PNG、zip 用的那个）和 Adler-32（zlib 流的校验，RFC 1950）。
// CRC32 平常一次 8 个字节查 8 张表（slicing-by-8，表在编译期算好）；有无进位乘法指令的机器（x86 的 PCLMULQDQ、
// ARM 的 PMULL）长一点的走折叠，快十来倍。
import builtin;

// 一段数据的 CRC32
pub fn crc32(data: []const u8) u32 {
    return crc32_update(0, data);
}

// 接着算：crc32_update(crc32(a), b) == crc32(a ++ b)
pub fn crc32_update(crc: u32, data: []const u8) u32 {
    var c = ~crc;
    var p = data;
    if (comptime builtin.arch == "x86_64" or builtin.arch == "aarch64") {
        if (p.len >= 64 and #cpu_supports(carry_less)) {
            const whole = p.len & ~(15 as usize);
            c = fold(c, p[0..whole]);
            p = p[whole..];
        }
    }
    while (p.len >= 8) {
        const lo = (p[0] as u32 | (p[1] as u32) << 8 | (p[2] as u32) << 16 | (p[3] as u32) << 24) ^ c;
        const hi = p[4] as u32 | (p[5] as u32) << 8 | (p[6] as u32) << 16 | (p[7] as u32) << 24;
        c = crc_tables[7][lo & 0xff] ^ crc_tables[6][(lo >> 8) & 0xff] ^ crc_tables[5][(lo >> 16) & 0xff] ^ crc_tables[4][lo >> 24] ^
            crc_tables[3][hi & 0xff] ^ crc_tables[2][(hi >> 8) & 0xff] ^ crc_tables[1][(hi >> 16) & 0xff] ^ crc_tables[0][hi >> 24];
        p = p[8..];
    }
    for b in p { c = crc_tables[0][(c ^ b) & 0xff] ^ (c >> 8); }
    return ~c;
}

// 有没有无进位乘法的指令、编译时要的特性叫什么（ARM 的 PMULL 算在 aes 里）。整个折叠都标上：里面的小函数才能内联进来
const carry_less = if (builtin.arch == "x86_64") "pclmul" else "pmull";
const folding = if (builtin.arch == "x86_64") "pclmul" else if (builtin.arch == "aarch64") "aes" else ""; // 别的走不到折叠：不标

// 把前面的一段“挪”到后面几个字节的位置上再叠起来，余数不变：挪 n 位就是乘上 x^n 的余数（两半各乘一个）。
// 四路各 16 个字节一起往后挪 64 个字节，最后并成一路，再约到 32 位（Intel 白皮书
// Fast CRC Computation for Generic Polynomials Using PCLMULQDQ，按位反过来的那种；常数是它表里的）。data 是 16 的倍数、至少 64
@target(folding)
fn fold(c: u32, data: []const u8) u32 {
    var x = #zero([4]u128);
    for *o, i in &x, [0..) { o.* = block(data, i); }
    x[0] ^= c;
    var at: usize = 64;
    while (at + 64 <= data.len) : (at += 64) {
        for *o, i in &x, [0..) { o.* = shifted(o.*, 0x154442bd4, 0x1c6e41596) ^ block(data, at / 16 + i); }
    }
    var r = x[0];
    for next in x[1..] { r = shifted(r, 0x1751997d0, 0x0ccaa009e) ^ next; }
    while (at < data.len) : (at += 16) r = shifted(r, 0x1751997d0, 0x0ccaa009e) ^ block(data, at / 16);
    // 128 → 64 → 32
    r = r >> 64 ^ times(r, 0x0ccaa009e);
    r = r >> 32 ^ times(r & 0xffffffff, 0x163cd6124);
    const q = times(r & 0xffffffff, 0x1f7011641) & 0xffffffff;
    return #trunc(u32, (r ^ times(q, 0x1db710641)) >> 32);
}

@inline(.always)
fn block(data: []const u8, i: usize) u128 {
    return #bit_cast(u128, #load(#Vector(16, u8), data[i * 16 ..])); // 只在小端的机器上走这条
}

// x 的低 64 位乘 k
@target(folding)
@inline(.always)
fn times(x: u128, k: u64) u128 {
    return #clmul(#trunc(u64, x) as u128, k as u128);
}

@target(folding)
@inline(.always)
fn shifted(x: u128, low: u64, high: u64) u128 {
    return times(x, low) ^ times(x >> 64, high);
}

// crc_tables[0][n] 是 n 这一个字节的余数（多项式 0xedb88320，0x04c11db7 反过来）；
// crc_tables[k][n] 是 n 后面再跟 k 个 0 字节的余数
const crc_tables = comptime make_crc_tables();

fn make_crc_tables() [8][256]u32 {
    var t: [8][256]u32 = undefined;
    for i in [0..256) {
        var c = i as u32;
        for _ in [0..8) { c = if (c & 1 != 0) 0xedb88320 ^ (c >> 1) else c >> 1; }
        t[0][i] = c;
    }
    for k in [1..8) {
        for i in [0..256) { t[k][i] = (t[k - 1][i] >> 8) ^ t[0][t[k - 1][i] & 0xff]; }
    }
    return t;
}

// 一段数据的 Adler-32
pub fn adler32(data: []const u8) u32 {
    return adler32_update(1, data);
}

const w = if (#lanes(u8) > 16) #lanes(u8) else 16; // 一次几个字节

// w、w - 1、…、1：一段里每个字节进 s2 几次
const left_after = comptime countdown();

fn countdown() #Vector(w, u16) {
    var t: [w]u16 = undefined;
    for *x, i in &t, [0..) { x.* = (w - i) as u16; }
    return t as #Vector(w, u16);
}

// 接着算（从 1 开始）：两个模 65521 的和，攒到 5552 个字节才取一次模（再多 u32 会溢出）。
// 一次一段：段前的 s1 进 s2 共 w 次，段里的每个字节进 s2 的次数是它和后面的一共几个
pub fn adler32_update(adler: u32, data: []const u8) u32 {
    var s1 = adler & 0xffff;
    var s2 = adler >> 16;
    var p = data;
    while (p.len > 0) {
        const n = #min(p.len, 5552);
        var at: usize = 0;
        while (at + w <= n) : (at += w) {
            const x = #load(#Vector(w, u8), p[at..]);
            s2 += s1 * w + #reduce_add((x as #Vector(w, u16) * left_after) as #Vector(w, u32));
            s1 += #reduce_add(x as #Vector(w, u32));
        }
        for x in p[at..n] {
            s1 += x;
            s2 += s1;
        }
        s1 %= 65521;
        s2 %= 65521;
        p = p[n..];
    }
    return s2 << 16 | s1;
}

test "CRC32 和 Adler-32：已知的值、分段接着算一样" {
    try #expect(crc32("") == 0);
    try #expect(crc32("123456789") == 0xcbf43926);
    try #expect(crc32("The quick brown fox jumps over the lazy dog") == 0x414fa339);
    try #expect(crc32_update(crc32("The quick brown "), "fox jumps over the lazy dog") == 0x414fa339);
    var long: [700]u8 = undefined;
    var slow: u32 = ~(0 as u32); // 一个字节一个字节地查，和整段的比
    for *x, i in &long, [0 as u32 ..) {
        x.* = #trunc(u8, i *% 2654435761 >> 11);
        slow = crc_tables[0][(slow ^ x.*) & 0xff] ^ (slow >> 8);
        try #expect(crc32(long[0 .. i as usize + 1]) == ~slow);
    }
    try #expect(crc32_update(crc32(long[0..333]), long[333..]) == ~slow);
    try #expect(adler32("") == 1);
    try #expect(adler32("Wikipedia") == 0x11e60398);
    try #expect(adler32_update(adler32("Wiki"), "pedia") == 0x11e60398);
    var mixed: [6000]u8 = undefined;
    var a: u32 = 1; // 一个字节一个字节地算，和整段的比
    var b: u32 = 0;
    for *x, i in &mixed, [0 as u32 ..) {
        x.* = #trunc(u8, i *% 2654435761 >> 13);
        a = (a + x.*) % 65521;
        b = (b + a) % 65521;
        if (i % 97 == 0) try #expect(adler32(mixed[0 .. i as usize + 1]) == b << 16 | a);
    }
    try #expect(adler32(&mixed) == b << 16 | a);
    var big: [20000]u8 = undefined;
    for i in [0..big.len) { big[i] = 0xff; }
    try #expect(adler32(&big) == adler32_update(adler32(big[0..7000]), big[7000..]));
}

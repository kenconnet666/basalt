// CRC32（IEEE 802.3：zlib、gzip、PNG、zip 用的那个）和 Adler-32（zlib 流的校验，RFC 1950）。
// CRC32 一次 8 个字节查 8 张表（slicing-by-8，表在编译期算好）。

// 一段数据的 CRC32
pub fn crc32(data: []const u8) u32 {
    return crc32_update(0, data);
}

// 接着算：crc32_update(crc32(a), b) == crc32(a ++ b)
pub fn crc32_update(crc: u32, data: []const u8) u32 {
    var c = ~crc;
    var p = data;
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

// 接着算（从 1 开始）：两个模 65521 的和，攒到 5552 个字节才取一次模（再多 u32 会溢出）
pub fn adler32_update(adler: u32, data: []const u8) u32 {
    var s1 = adler & 0xffff;
    var s2 = adler >> 16;
    var p = data;
    while (p.len > 0) {
        const n = #min(p.len, 5552);
        for x in p[0..n] {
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
    #expect(crc32("") == 0) catch |err| return err;
    #expect(crc32("123456789") == 0xcbf43926) catch |err| return err;
    #expect(crc32("The quick brown fox jumps over the lazy dog") == 0x414fa339) catch |err| return err;
    #expect(crc32_update(crc32("The quick brown "), "fox jumps over the lazy dog") == 0x414fa339) catch |err| return err;
    #expect(adler32("") == 1) catch |err| return err;
    #expect(adler32("Wikipedia") == 0x11e60398) catch |err| return err;
    #expect(adler32_update(adler32("Wiki"), "pedia") == 0x11e60398) catch |err| return err;
    var big: [20000]u8 = undefined;
    for i in [0..big.len) { big[i] = 0xff; }
    #expect(adler32(&big) == adler32_update(adler32(big[0..7000]), big[7000..])) catch |err| return err;
}

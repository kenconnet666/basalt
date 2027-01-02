// 对称加密在每个平台上都算出一样的：有 AES 指令的走硬件，没有的（32 位 x86、RISC-V、WebAssembly、大端的 s390x……）走软件；
// ChaCha20 按机器的向量宽度几块一起算。值是 Python 的 cryptography（OpenSSL）算的
// #output: gcm128 381a723d 446d4ae5d71bbe3ed6c0bece74b43f5d
// #output: gcm256 d3f4d75d 2dcdbb2277c6cf9e26ae16c687ea7602
// #output: cbc128 9b65bda8
// #output: cbc256 8cb6c530
// #output: ctr256 1318465a
// #output: ctr little a4d63f9b
// #output: chacha 3c1c92f6
// #output: aead 89ff21b8 9f0afb9f4925e1640ce5f838b97c5b36
// #output: back: true true true true
import std.core.hash;
import std.crypto;
import std.io;

fn filled(comptime n: usize, from: u8) [n]u8 {
    var out: [n]u8 = undefined;
    for *x, i in &out, [0..) { x.* = #trunc(u8, i * 7 + from); }
    return out;
}

pub fn main() !void {
    const text = filled(1000, 3); // 不是整块的；够几块并着算的
    const k16 = filled(16, 0x40);
    const k32 = filled(32, 0x60);
    const nonce = filled(12, 1);
    const iv = filled(16, 0xf0);
    var ct: [1008]u8 = undefined;
    var back: [1008]u8 = undefined;
    var tag: [16]u8 = undefined;
    var ok: [4]bool = undefined;

    crypto.Aes128Gcm.encrypt(ct[0..1000], &tag, &text, "header", nonce, k16);
    io.println($"gcm128 {hash.crc32(ct[0..1000]):08x} {tag:x}");
    try crypto.Aes128Gcm.decrypt(back[0..1000], ct[0..1000], tag, "header", nonce, k16);
    ok[0] = back[0..1000].eql(&text);
    crypto.Aes256Gcm.encrypt(ct[0..1000], &tag, &text, "", nonce, k32);
    io.println($"gcm256 {hash.crc32(ct[0..1000]):08x} {tag:x}");
    try crypto.Aes256Gcm.decrypt(back[0..1000], ct[0..1000], tag, "", nonce, k32);
    ok[1] = back[0..1000].eql(&text);

    crypto.Aes128Cbc.encrypt(&ct, &text, iv, k16);
    io.println($"cbc128 {hash.crc32(&ct):08x}");
    ok[2] = (try crypto.Aes128Cbc.decrypt(&back, &ct, iv, k16)).eql(&text);
    crypto.Aes256Cbc.encrypt(&ct, &text, iv, k32);
    io.println($"cbc256 {hash.crc32(&ct):08x}");

    var ctr = crypto.Aes256Ctr.init(k32, iv);
    for cut in ([_][2]usize{ .{ 0, 5 }, .{ 5, 700 }, .{ 700, 1000 } }) { ctr.xor(ct[cut[0]..cut[1]], text[cut[0]..cut[1]]); }
    io.println($"ctr256 {hash.crc32(ct[0..1000]):08x}");
    var one = #zero([16]u8);
    one[0] = 1;
    var little = crypto.AesCtr(crypto.AesKey256, .little).init(k32, one);
    little.xor(ct[0..1000], &text);
    io.println($"ctr little {hash.crc32(ct[0..1000]):08x}");

    var c = crypto.ChaCha20.init(k32, 7, nonce);
    for cut in ([_][2]usize{ .{ 0, 5 }, .{ 5, 700 }, .{ 700, 1000 } }) { c.xor(ct[cut[0]..cut[1]], text[cut[0]..cut[1]]); }
    io.println($"chacha {hash.crc32(ct[0..1000]):08x}");
    crypto.ChaCha20Poly1305.encrypt(ct[0..1000], &tag, &text, "header", nonce, k32);
    io.println($"aead {hash.crc32(ct[0..1000]):08x} {tag:x}");
    try crypto.ChaCha20Poly1305.decrypt(back[0..1000], ct[0..1000], tag, "header", nonce, k32);
    ok[3] = back[0..1000].eql(&text);
    io.println($"back: {ok[0]} {ok[1]} {ok[2]} {ok[3]}");
}

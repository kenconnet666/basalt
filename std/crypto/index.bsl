//*
密码学（docs/std.md 第 6 节）：自己写（参考 Zig 的 std.crypto、BoringSSL / ring），碰到密钥的都按常数时间写（不按秘密分支、不按秘密查表）。

    const d = crypto.Sha256.hash(data);
    var mac: [32]u8 = undefined;
    crypto.Hmac(crypto.Sha256).create(&mac, msg, key);
    var key: [32]u8 = undefined;
    crypto.random_bytes(&key);
*//

pub import .sha2.{Sha224, Sha256, Sha384, Sha512, Sha32, Sha64};
pub import .kdf.{Hmac, Hkdf, timing_safe_eql, random_bytes};
pub import .chacha.{ChaCha20Poly1305, Poly1305, chacha20_xor};
pub import .curve25519.{X25519, Ed25519};
pub import .aes.{Aes128Gcm, Aes256Gcm, AesGcm, AesKey};
pub import .aes_cpu.{aes_hw}; // 这个架构有没有 AES 的指令（TLS 没有时只协商 ChaCha20-Poly1305）
pub import .ecc.{P256, P384, Curve};
pub import .rsa.{RsaPublicKey, RsaPrivateKey, verify_pkcs1v15, verify_pss, sign_pkcs1v15, sign_pss};
pub import .sha1.{Sha1};
pub import .sha3;
pub import .blake2.{Blake2b, Blake2s, Blake2b512, Blake2s256};

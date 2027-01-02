//*
密码学（docs/std.md 第 6 节）：自己写（参考 Zig 的 std.crypto、BoringSSL / ring），碰到密钥的都按常数时间写（不按秘密分支、不按秘密查表）。
按文件夹：hash/（SHA-1、SHA-2、SHA-3、BLAKE2）、cipher/（AES-GCM、ChaCha20-Poly1305）、pk/（RSA、ECDSA / ECDH 的 P-256 / P-384、X25519 / Ed25519，
和它们共用的蒙哥马利乘法）；kdf.bsl 是 HMAC、HKDF、常数时间的比较、随机数。对外都经这里（std.crypto.Sha256 这样）。

    const d = crypto.Sha256.hash(data);
    const mac = crypto.Hmac(crypto.Sha256).mac(key, msg);
    var key: [32]u8 = undefined;
    crypto.random_bytes(&key);
    const session = crypto.random_token(a);         // 会话号、重设密码的链接：猜不出来的 32 个字
*//

pub import .hash.sha2.{Sha224, Sha256, Sha384, Sha512, Sha2};
pub import .kdf.{Hmac, Hkdf, Pbkdf2, timing_safe_eql, random_bytes, random_token, uuid_v4, uuid_v7};
pub import .cipher.chacha.{ChaCha20Poly1305, Poly1305, ChaCha20, chacha20_xor};
pub import .pk.curve25519.{X25519, Ed25519};
pub import .cipher.aes.{Aes128Gcm, Aes256Gcm, AesGcm, AesKey, AesInverse, aes_fast};
pub import .cipher.aes.{Aes128Cbc, Aes256Cbc, AesCbc, Aes128Ctr, Aes256Ctr, AesCtr, AesKey128, AesKey192, AesKey256};
pub import .pk.ecc.{P256, P384, Curve};
pub import .pk.rsa.{RsaPublicKey, RsaPrivateKey, verify_pkcs1v15, verify_pss, sign_pkcs1v15, sign_pss, encrypt_oaep};
pub import .pk.key.{PrivateKey, PublicKey}; // 从 PEM 读，是哪种看文件
pub import .jwt; // 登录以后发的令牌：crypto.jwt.sign / verify
pub import .totp; // 手机验证器上的 6 位数
pub import .hash.sha1.{Sha1};
pub import .hash.md5.{Md5}; // 只给 PostgreSQL 的 md5 认证这类协议用
pub import .hash.sha3;
pub import .hash.blake2.{Blake2b, Blake2s, Blake2b512, Blake2s256};
pub import .hash.argon2.{Argon2, hash_password, verify_password, needs_rehash};

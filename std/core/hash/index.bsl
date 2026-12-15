//*
哈希（docs/std.md 第 1 节）：
  rapidhash（rapid.bsl）：非密码学哈希，显式种子和 #hash 的字节串共用同一份实现；
  CRC32、Adler-32（crc32.bsl）：gzip / zlib、PNG、zip 用的校验；
  BLAKE3（blake3.bsl）：密码学的哈希、带密钥的 MAC、派生密钥，输出可以任意长。
*//

pub import .crc32.{crc32, crc32_update, adler32, adler32_update};
pub import .xxhash.{Xxh64, xxh64};
pub import .blake3.{Blake3, blake3};
pub import .rapid.{rapidhash};

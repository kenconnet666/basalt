//*
哈希（docs/std.md 第 1 节）：
  rapidhash：默认的（HashMap、#hash 用的就是它）。C 实现在运行时里（runtime/third_party/rapidhash）：
    生成的代码给 []const u8 算 #hash 时调运行时的 bs_hash_bytes，同一份实现，这里只包一层；
  CRC32、Adler-32（crc32.bsl）：gzip / zlib、PNG、zip 用的校验；
  BLAKE3（blake3.bsl）：密码学的哈希、带密钥的 MAC、派生密钥，输出可以任意长。
*//

pub import .crc32.{crc32, crc32_update, adler32, adler32_update};
pub import .xxhash.{Xxh64, xxh64};
pub import .blake3.{Blake3, blake3};

extern fn bs_rapidhash(p: [*]const u8, n: usize, seed: u64) u64;

// rapidhash：快、质量好，不是密码学的
pub fn rapidhash(data: []const u8, seed: u64) u64 {
    return bs_rapidhash(data.ptr, data.len, seed);
}

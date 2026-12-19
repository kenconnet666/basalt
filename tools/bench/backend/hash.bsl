// 哈希：整数运算、移位、128 位乘（rapidhash）、按块的循环（SHA-256、BLAKE3、CRC32）
import std.core.hash;
import std.crypto;

var sink: u64 = 0;

bench "rapidhash 1 MiB" {
    sink +%= hash.rapidhash(noise(), 7);
}

bench "BLAKE3 1 MiB" {
    sink +%= hash.blake3(noise())[0];
}

bench "SHA-256 1 MiB" {
    sink +%= crypto.Sha256.hash(noise())[0];
}

bench "CRC32 1 MiB" {
    sink +%= hash.crc32(noise());
}

// deflate 的格式（RFC 1951）和外面的两种容器（zlib RFC 1950、gzip RFC 1952）：解压、压缩都用的常量和类型。

// 压缩流外面包的是什么
@instead(
    "zstd", "zst", "brotli", "br", "lz4",
    "zstd is a format of its own: 'compress.zstd.compress(a, data, .{})' and 'compress.zstd.decompress(a, bytes)'; brotli and lz4 aren't in the library"
)
pub const Container = enum {
    raw, // 只有 deflate 的数据
    zlib, // 2 字节的头 + 数据 + Adler-32（大端）
    gzip, // 10 字节起的头 + 数据 + CRC-32 和长度（小端）；解压时连着的几个成员当一个流
};

// 解压出错的原因（Decompressor 当 io.Reader 用时读到坏数据只能报 read_failed，原因在它的 failure 里）
// 会返回的错误：
//   error.truncated：数据没完就没了
//   error.bad_header：zlib / gzip 的头不对（压缩方法、校验位、保留位）
//   error.bad_block_type：块的类型是 3
//   error.bad_stored_length：不压缩的块的 LEN 和 NLEN 对不上
//   error.bad_code_lengths：动态块的码长不对：个数超了、重复没有前一个、码不完整或者超额、没有块结束的码
//   error.bad_symbol：解出了不该出现的符号（286、287、距离 30、31，没用到的码）
//   error.bad_distance：距离比已经解出来的还远
//   error.checksum_mismatch：校验和对不上
//   error.size_mismatch：gzip 尾上记的长度对不上
//   error.read_failed：底下的 Reader 出错
//   error.out_of_memory

pub const window_len: usize = 32768; // 最远往回 32 KiB
pub const min_match: u32 = 3;
pub const max_match: u32 = 258;
pub const end_of_block: u32 = 256;
pub const num_litlen: u32 = 288; // 字面量 / 长度的符号（286、287 不用）
pub const num_dist: u32 = 32; // 距离的符号（30、31 不用）
pub const num_precode: u32 = 19; // 码长的码
pub const max_code_len: u32 = 15;
pub const max_precode_len: u32 = 7;

// 长度符号 257 + i 的基数和额外位数
pub const length_base = [29]u16{
    3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258
};
pub const length_extra = [29]u8{
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0
};
// 距离符号 i 的基数和额外位数
pub const dist_base = [30]u16{
    1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145,
    8193, 12289, 16385, 24577
};
pub const dist_extra = [30]u8{
    0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13
};
// 动态块的头里码长的码按这个顺序给
pub const precode_order = [19]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };

// 固定码（块类型 1）的码长：字面量 / 长度 0..143 是 8、144..255 是 9、256..279 是 7、280..287 是 8；距离都是 5
pub fn fixed_litlen_lens() [288]u8 {
    var lens: [288]u8 = undefined;
    for i in [0..288) { lens[i] = if (i < 144) 8 else if (i < 256) 9 else if (i < 280) 7 else 8; }
    return lens;
}

// gzip 头的标志位
pub const gzip_ftext: u8 = 1;
pub const gzip_fhcrc: u8 = 2;
pub const gzip_fextra: u8 = 4;
pub const gzip_fname: u8 = 8;
pub const gzip_fcomment: u8 = 16;

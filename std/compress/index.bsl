//*
压缩（docs/std.md 第 6 节）：deflate（RFC 1951）的解压和压缩，外面可以包 zlib（RFC 1950）/ gzip（RFC 1952）。

    const packed = try compress.compress(a, data, .{ .container = .gzip, .level = 6 });
    const data = try compress.decompress(a, packed, .gzip);

一个文件夹打成包、包解到文件夹（.zip、.tar、.tar.gz、.tar.zst；files.bsl）：

    try compress.pack(fs, a, "site", "site.zip");
    const n = try compress.unpack(fs, a, try io.read_file(fs, a, "site.zip"), "out");

流式的：Decompressor 包在一个 io.Reader 外面、自己也是 io.Reader（坏数据时 read 报 read_failed，原因在 failure）；
Compressor 包在一个 io.Writer 外面、自己也是 io.Writer（flush 推出到现在为止的，finish 写最后一块和尾）。

zstd（RFC 8878）：compress.zstd.compress(a, data, .{ .level = 3 }) 压整份，compress.zstd.decompress(a, bytes) 一次解完，
compress.zstd.Decompressor 流式的（同样是 io.Reader）。同样的内容 zstd 比 gzip 又小又快，要给只认 gzip 的用才选 gzip。
*//

pub import .format.{Container};
pub import .inflate.{Decompressor, decompress};
pub import .deflate.{Compressor, Options, compress};
pub import .zstd;
pub import .tar; // 归档（ustar / pax）
pub import .zip; // 归档
pub import .files.{PackOptions, UnpackOptions, gather, pack, read_archive, unpack, unpack_entries, unpack_file};

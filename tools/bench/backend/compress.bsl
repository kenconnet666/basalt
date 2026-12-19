// 压缩：deflate 压缩和解压（分支多、按位读写、查表）
import std.compress;
import std.core.mem;

var packed_cache: ?[]u8 = null;

fn packed_text() []const u8 {
    if (packed_cache) |p| return p;
    const p = compress.compress(alloc(), text(), .{}) catch unreachable;
    packed_cache = p;
    return p;
}

bench "deflate 压缩 1 MiB 文本" {
    const p = try compress.compress(alloc(), text(), .{});
    mem.free(alloc(), p as []u8);
}

bench "inflate 解压 1 MiB 文本" {
    const raw = try compress.decompress(alloc(), packed_text(), .raw);
    mem.free(alloc(), raw as []u8);
}

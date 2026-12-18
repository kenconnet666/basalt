//! zip 归档（PKWARE 的 APPNOTE）：读。解开下载的包（GitHub 的源码包、release 的 .zip 产物）用。从结尾的中央目录读起，
//! 认 zip64（条目、偏移、大小超过 32 位的）；方法只有不压缩（0）和 deflate（8），加密的报 error.unsupported；每项核对 CRC-32。
//! 和 tar 给一样的 Entry（std.compress.tar），解开包的地方一种写法。按 Python 的 zipfile 打的包对拍（testdata/sample.zip，tools/compress_fixtures.py 生成）
//!
//! 读出来的 data：不压缩的指着传进来的字节，deflate 的从 a 分配；path 从 a 分配。
//! 会返回的错误：error.truncated、error.bad_archive（签名、长度不对）、error.unsupported（加密、别的压缩方法、分卷）、
//! error.checksum_mismatch，和 deflate 解压的错误（format.bsl）

import std.core.mem;
import std.core.hash.{crc32};
import std.core.collections.{List};
import .tar.{Entry};
import .inflate.{decompress};

const sig_local: u32 = 0x04034b50;
const sig_central: u32 = 0x02014b50;
const sig_end: u32 = 0x06054b50;
const sig_end64: u32 = 0x06064b50;
const sig_locator64: u32 = 0x07064b50;

pub fn read(a: mem.Allocator, data: []const u8) ![]Entry {
    const dir = try find_directory(data);
    var out = List(Entry).init(a);
    errdefer out.deinit();
    var at = dir.offset;
    for _ in [0..dir.count) {
        if (at + 46 > data.len) return error.truncated;
        if (le(u32, data, at) != sig_central) return error.bad_archive;
        const made_by = (le(u16, data, at + 4) as usize);
        const flags = (le(u16, data, at + 8) as usize);
        const method = (le(u16, data, at + 10) as usize);
        const crc = le(u32, data, at + 16);
        var packed_size: u64 = le(u32, data, at + 20);
        var size: u64 = le(u32, data, at + 24);
        const name_len = (le(u16, data, at + 28) as usize);
        const extra_len = (le(u16, data, at + 30) as usize);
        const comment_len = (le(u16, data, at + 32) as usize);
        const attrs = le(u32, data, at + 38);
        var local: u64 = le(u32, data, at + 42);
        const name_at = at + 46;
        const extra_at = name_at + name_len;
        const next = extra_at + extra_len + comment_len;
        if (next > data.len) return error.truncated;
        // zip64 的扩展（id 1）：按顺序只放 32 位里放不下的那几个
        var x = extra_at;
        while (x + 4 <= extra_at + extra_len) {
            const id = (le(u16, data, x) as usize);
            const len = (le(u16, data, x + 2) as usize);
            if (id == 1) {
                var f = x + 4;
                if (size == 0xffffffff) { size = u64_at(data, f); f += 8; }
                if (packed_size == 0xffffffff) { packed_size = u64_at(data, f); f += 8; }
                if (local == 0xffffffff) { local = u64_at(data, f); f += 8; }
            }
            x += 4 + len;
        }
        at = next;
        var name = data[name_at .. name_at + name_len];
        const is_dir = name.len > 0 and name[^1] == '/';
        while (name.len > 0 and name[^1] == '/') name = name[0..^1];
        if (is_dir) {
            out.push(.{ .path = mem.dupe(a, u8, name), .kind = .dir });
            continue;
        }
        if (flags & 1 != 0) return error.unsupported; // 加密的
        // 本地头：名字、扩展的长度可能和中央目录的不一样，按它自己的算数据从哪起
        const l = local as usize;
        if (l + 30 > data.len) return error.truncated;
        if (le(u32, data, l) != sig_local) return error.bad_archive;
        const body_at = l + 30 + (le(u16, data, l + 26) as usize) + (le(u16, data, l + 28) as usize);
        if (packed_size > (data.len - #min(body_at, data.len)) as u64) return error.truncated;
        const body = data[body_at .. body_at + (packed_size as usize)];
        const content: []const u8 = switch (method) {
            0 => body,
            8 => try decompress(a, body, .raw),
            else => return error.unsupported,
        };
        if (content.len as u64 != size) return error.bad_archive;
        if (crc32(content) != crc) return error.checksum_mismatch;
        // Unix 上打的（made_by 的高字节是 3）：外部属性的高 16 位是 mode
        const unix = (made_by >> 8) == 3;
        const executable = unix and ((attrs >> 16) & 0o111) != 0;
        out.push(.{ .path = mem.dupe(a, u8, name), .data = content, .executable });
    }
    return out.to_owned_slice();
}

const Directory = struct { offset: usize, count: u64 };

// 中央目录在哪、几项：从结尾往前找结尾记录（后面可能跟着最多 64 KiB 的注释），32 位放不下的看 zip64 的
fn find_directory(data: []const u8) !Directory {
    if (data.len < 22) return error.truncated;
    var at = data.len - 22;
    const stop = if (data.len > 22 + 0xffff) data.len - 22 - 0xffff else 0;
    while (le(u32, data, at) != sig_end) {
        if (at == stop) return error.bad_archive;
        at -= 1;
    }
    if ((le(u16, data, at + 4) as usize) != 0 or (le(u16, data, at + 6) as usize) != 0) return error.unsupported; // 分卷的
    var count: u64 = (le(u16, data, at + 10) as usize);
    var offset: u64 = le(u32, data, at + 16);
    if ((count == 0xffff or offset == 0xffffffff) and at >= 20 and le(u32, data, at - 20) == sig_locator64) {
        const end64 = u64_at(data, at - 20 + 8) as usize;
        if (end64 + 56 > data.len or le(u32, data, end64) != sig_end64) return error.bad_archive;
        count = u64_at(data, end64 + 32);
        offset = u64_at(data, end64 + 48);
    }
    if (offset > data.len as u64) return error.truncated;
    return .{ .offset = offset as usize, .count };
}

// 小端的一个 T（宽度跟着类型）
fn le(T: type, b: []const u8, at: usize) T {
    return mem.int_at(T, b, at, .little);
}

fn u64_at(d: []const u8, at: usize) u64 {
    return mem.read(u64, d[at..].ptr, .little);
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "zip：读 Python 的 zipfile 打的包（不压缩的、deflate 的、目录、可执行位、中文名字）" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const es = try read(a, #embed_file("testdata/sample.zip"));
    try #expect(es.len == 5);
    try #expect(es[0].path == "pkg" and es[0].kind == .dir);
    try #expect(es[1].path == "pkg/package.jsonc" and es[1].data == "{ \"name\": \"pkg\" }\n");
    try #expect(es[2].path == "pkg/run.sh" and es[2].executable and es[2].data == "#!/bin/sh\necho hi\n");
    try #expect(es[3].path == "pkg/中文.txt" and es[3].data.len == 3000 and !es[3].executable);
    try #expect(es[4].path == "pkg/empty.txt" and es[4].data.len == 0);
}

test "zip：截断的、改了内容的报错" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const data = #embed_file("testdata/sample.zip");
    try #expect_error(error.truncated, read(a, data[0..10]));
    try #expect_error(error.bad_archive, read(a, data[0 .. data.len - 30])); // 结尾记录切掉了
    var bad = mem.dupe(a, u8, data);
    bad[30 + "pkg/".len + 1] ^= 1; // 不压缩那一项（package.jsonc）的内容改一位：本地头 30 字节 + 名字之后。目录那项没有内容，第一个文件跟在后面
    _ = read(a, bad) catch |e| {
        try #expect(e == error.checksum_mismatch or e == error.bad_archive);
        return;
    };
}

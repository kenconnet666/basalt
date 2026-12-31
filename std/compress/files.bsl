//*
文件夹和归档之间（2026-12-30）：打包、解包、认是哪种归档。格式照内容认（.zip、.tar，外面包着 gzip、zstd 的 tar），打的时候照文件名的扩展名。

    try compress.pack(fs, a, "site", "backup/site.tar.zst");                       // 照扩展名：.zip .tar .tar.gz .tgz .tar.zst
    const n = try compress.unpack(fs, a, bytes, "out", .{ .strip = 1 });           // 去掉最外面那层（GitHub 的源码包）
    for e in try compress.read_archive(a, bytes) { … e.path、e.data … }            // 只看，不落盘

包里的路径不可信：绝对路径、带盘符的、有 .. 的一律报 error.unsafe_path，一个都不写（先全部查过再动手）。
修改时间记在包里，解出来的文件是现在的时间；收文件时不看可执行位（自己定的：文件的接口还没有这两样）。链接、设备不管（tar 读的时候跳过）。
会返回的错误：error.unknown_format、error.unsafe_path，和 tar、zip、解压、读写文件的那些。
*//

import std.core.mem;
import std.core.collections.{List};
import std.io;
import std.io.path;
import .tar;
import .zip;
import .tar.{Entry};
import .inflate.{decompress};
import .deflate.{compress};
import .zstd;

/// 认内容是哪种归档、全部读出来。路径、解压出来的从 a 分配（给个 Arena 最省事）；没压缩的 data 指着 bytes
pub fn read_archive(a: mem.Allocator, bytes: []const u8) ![]Entry {
    if (bytes.starts_with("PK\x03\x04") or bytes.starts_with("PK\x05\x06")) return zip.read(a, bytes); // 后面那个是空的包
    if (bytes.starts_with("\x1f\x8b")) return tar_of(a, try decompress(a, bytes, .gzip));
    if (bytes.starts_with("\x28\xb5\x2f\xfd")) return tar_of(a, try zstd.decompress(a, bytes));
    return tar_of(a, bytes);
}

fn tar_of(a: mem.Allocator, bytes: []const u8) ![]Entry {
    const empty = bytes.len >= 1024 and !bytes[0..1024].any(|x| => x != 0); // 空的 tar：两个全零的块
    if (!empty and (bytes.len < 262 or bytes[257..262] != "ustar")) return error.unknown_format;
    return tar.read(a, bytes);
}

pub const UnpackOptions = struct {
    strip: u32 = 0, // 去掉路径最前面几层；整个都去掉了的不写
};

/// 解到 dir 底下（没有就建），已经有的文件盖掉；给写了几个文件
@also_called("extract", "extract_all", "unzip", "untar")
pub fn unpack(fs: io.Io, a: mem.Allocator, bytes: []const u8, dir: []const u8, o: UnpackOptions = .{}) !usize {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    return unpack_entries(fs, a, try read_archive(arena.allocator(), bytes), dir, o);
}

/// 同 unpack，给读好了的（挑过、改过名字的）
pub fn unpack_entries(
    fs: io.Io,
    a: mem.Allocator,
    entries: []const Entry,
    dir: []const u8,
    o: UnpackOptions = .{}
) !usize {
    for *e in entries { if (!safe(e.path)) return error.unsafe_path; }
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    try fs.make_path(dir);
    var n: usize = 0;
    for *e in entries {
        const inner = stripped(e.path, o.strip) ?? continue;
        const to = path.join(al, dir, inner);
        if (e.kind == .dir) {
            try fs.make_path(to);
            continue;
        }
        try fs.make_path(path.parent(to));
        if (e.executable) try io.write_executable(fs, al, to, e.data) else try io.write_file(fs, to, e.data);
        n += 1;
    }
    return n;
}

// 出不了要解到的文件夹：相对的、没有 ..、没有盘符（Windows 上 a:b 还能是别的数据流）
fn safe(p: []const u8) bool {
    if (p.len == 0 or path.is_absolute(p) or p.starts_with("\\") or p.contains(":")) return false;
    for part in p.split_any("/\\") { if (part == "..") return false; }
    return true;
}

fn stripped(p: []const u8, n: u32) ?[]const u8 {
    var rest = p;
    for _ in [0..n) { rest = (rest.split_once("/") ?? return null).tail; }
    return if (rest.len == 0) null else rest;
}

/// dir 底下的全部（照 .gitignore 跳过不要的话先用 io.walk_unignored 自己挑）：路径相对 dir，按字的先后排好；内容、路径从 a 分配
pub fn gather(fs: io.Io, a: mem.Allocator, dir: []const u8, skip: ?Fn(io.WalkEntry) bool = null) ![]Entry {
    var out = List(Entry).init(a);
    errdefer out.deinit();
    for rel in try io.walk(fs, a, dir, skip) {
        const full = path.join(a, dir, rel);
        const st = try fs.stat(full);
        if (st.is_dir) continue;
        out.push(.{
            .path = rel,
            .data = try io.read_file(fs, a, full),
            .modified = st.modified_ns.div_floor(1_000_000_000)
        });
    }
    return out.to_owned_slice();
}

/// 把 dir 打成 to：照扩展名 .zip、.tar、.tar.gz / .tgz、.tar.zst；别的是 error.unknown_format。整个写好了才换上（write_atomic）
@also_called("archive", "create", "zip_dir", "tar_dir", "make_archive")
pub fn pack(fs: io.Io, a: mem.Allocator, dir: []const u8, to: []const u8, skip: ?Fn(io.WalkEntry) bool = null) !void {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const name = to.to_lower_ascii(al);
    const known = [_][]const u8{ ".zip", ".tar", ".tar.gz", ".tgz", ".tar.zst" };
    if (!known.any(|x| => name.ends_with(x))) return error.unknown_format;
    const entries = try gather(fs, al, dir, skip);
    const bytes = if (name.ends_with(".zip")) try zip.write(al, entries)
        else if (name.ends_with(".tar")) tar.write(al, entries)
        else if (name.ends_with("zst")) try zstd.compress(al, tar.write(al, entries))
        else try compress(al, tar.write(al, entries), .{ .container = .gzip });
    try io.write_atomic(fs, a, to, bytes);
}

// ---------------------------------------------------------------- 测试

import std.core.fmt;
import std.core.testing;

test "打包、解包来回一样：四种格式；去掉最外面一层；修改时间记着" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const fs = io.blocking();
    var tmp = try io.TempDir.create(testing.allocator(), "basalt-archive");
    defer tmp.deinit();
    const long = "长句子重复很多遍。".repeat(a, 500);
    try fs.make_path(tmp.file(a, "src/pkg/深/层"));
    try io.write_file(fs, tmp.file(a, "src/pkg/深/层/a.txt"), long);
    try io.write_file(fs, tmp.file(a, "src/pkg/b.bin"), "\x00\x01\x02");
    try io.write_file(fs, tmp.file(a, "src/pkg/empty"), "");
    for ext in [_][]const u8{ "zip", "tar", "tar.gz", "tar.zst" } {
        const to = tmp.file(a, fmt.alloc_print(a, $"out.{ext}"));
        try pack(fs, testing.allocator(), tmp.file(a, "src"), to);
        const bytes = try io.read_file(fs, a, to);
        if (ext != "tar") try #expect(bytes.len < 2000);
        const es = try read_archive(a, bytes);
        try #expect(es.len == 3 and es.all(|e| => e.modified > 1_700_000_000));
        const back = tmp.file(a, fmt.alloc_print(a, $"back-{ext}"));
        try #expect((try unpack(fs, testing.allocator(), bytes, back, .{ .strip = 1 })) == 3);
        try #expect((try io.read_file(fs, a, path.join(a, back, "深/层/a.txt"))) == long);
        try #expect((try io.read_file(fs, a, path.join(a, back, "b.bin"))) == "\x00\x01\x02");
    }
    try #expect_error(error.unknown_format, pack(fs, a, tmp.file(a, "src"), tmp.file(a, "out.rar")));
    try #expect_error(error.unknown_format, read_archive(a, "not an archive"));
}

test "路径想跑出去的一个都不写" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const fs = io.blocking();
    var tmp = try io.TempDir.create(testing.allocator(), "basalt-archive-bad");
    defer tmp.deinit();
    for bad in [_][]const u8{ "../x", "a/../../x", "/etc/x", "C:/x", "a\\..\\..\\x", "\\\\server\\x", "x:stream", "" } {
        const es = [_]Entry{ .{ .path = "good.txt", .data = "1" }, .{ .path = bad, .data = "2" } };
        try #expect_error(
            error.unsafe_path, unpack(fs, testing.allocator(), try zip.write(a, &es), tmp.file(a, "out"))
        );
    }
    try #expect(!io.exists(fs, tmp.file(a, "out/good.txt")));
}

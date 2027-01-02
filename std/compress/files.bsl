//*
文件夹和归档之间（2026-12-30）：打包、解包、认是哪种归档。格式照内容认（.zip、.tar，外面包着 gzip、zstd 的 tar），打的时候照文件名的扩展名。

    try compress.pack(fs, a, "site", "backup/site.tar.zst");                       // 照扩展名：.zip .tar .tar.gz .tgz .tar.zst
    const n = try compress.unpack(fs, a, bytes, "out", .{ .strip = 1 });           // 去掉最外面那层（GitHub 的源码包）
    const n = try compress.unpack_file(fs, a, "backup/site.tar.zst", "out");       // 直接从文件解，不整个读进来
    for e in try compress.read_archive(a, bytes) { … e.path、e.data … }            // 只看，不落盘
    const n = try compress.unpack_file(fs, a, "给你的.zip", "out", .{ .password = word }); // 带口令的 zip

几种格式打包、从文件解包都是一段段地读写，几 GB 的文件夹也只占几 MB。

包里的路径不可信：绝对路径、带盘符的、有 .. 的一律报 error.unsafe_path，一个都不写（先全部查过再动手；从文件解 tar 是边读边写，
碰到了就停在那里）。修改时间记在包里，解出来的文件是现在的时间；收文件时不看可执行位（自己定的：文件的接口还没有这两样）。链接、设备不管（tar 读的时候跳过）。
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
import .deflate as flate;
import .inflate as unflate;
import .zstd;

/// 认内容是哪种归档、全部读出来。路径、解压出来的从 a 分配（给个 Arena 最省事）；没压缩的 data 指着 bytes
pub fn read_archive(a: mem.Allocator, bytes: []const u8, o: zip.ReadOptions = .{}) ![]Entry {
    if (bytes.starts_with("PK\x03\x04") or bytes.starts_with("PK\x05\x06")) return zip.read(a, bytes, o); // 后面那个是空的包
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
    password: ?[]const u8 = null, // zip 的口令：要口令没给是 error.needs_password，不对是 error.wrong_password，都一个文件也不写
};

/// 解到 dir 底下（没有就建），已经有的文件盖掉；给写了几个文件
@also_called("extract", "extract_all", "unzip", "untar")
pub fn unpack(fs: io.Io, a: mem.Allocator, bytes: []const u8, dir: []const u8, o: UnpackOptions = .{}) !usize {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    return unpack_entries(fs, a, try read_archive(arena.allocator(), bytes, .{ .password = o.password }), dir, o);
}

/// 同 unpack，给读好了的（挑过、改过名字的）
pub fn unpack_entries(
    fs: io.Io,
    a: mem.Allocator,
    entries: []const Entry,
    dir: []const u8,
    o: UnpackOptions = .{}
) !usize {
    for *e in entries { if (!path.stays_inside(e.path)) return error.unsafe_path; }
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

/// 同 unpack，直接从归档文件解：一段段地读，几 GB 的也只占几 MB
@also_called("extract_file", "extract_archive", "unzip_file", "untar_file")
pub fn unpack_file(
    fs: io.Io, a: mem.Allocator, archive: []const u8, dir: []const u8, o: UnpackOptions = .{}
) !usize {
    const f = try fs.open(archive);
    defer f.close(fs);
    var head: [4]u8 = #zero([4]u8);
    _ = try f.read_at(fs, &head, 0);
    if (head[0..2] == "PK") {
        var m = try f.map(fs);
        defer m.deinit();
        return unzip(fs, a, m.bytes, dir, o);
    }
    var buf: [65536]u8 = undefined;
    var in = f.reader(fs, &buf);
    if (head[0..2] == "\x1f\x8b") {
        var z = unflate.Decompressor.init(a, in.reader(), .gzip);
        defer z.deinit();
        return untar(fs, a, z.reader(), dir, o) catch |e| return z.failure ?? e; // 真正的原因在解压那边
    }
    if (head == [_]u8{ 0x28, 0xb5, 0x2f, 0xfd }) {
        var z = zstd.Decompressor.init(a, in.reader());
        defer z.deinit();
        return untar(fs, a, z.reader(), dir, o) catch |e| return z.failure ?? e;
    }
    return untar(fs, a, in.reader(), dir, o);
}

fn unzip(fs: io.Io, a: mem.Allocator, bytes: []const u8, dir: []const u8, o: UnpackOptions) !usize {
    const z = try zip.Archive.open(a, bytes, .{ .password = o.password });
    defer z.deinit();
    try z.check_password();
    for *x in z.items { if (!path.stays_inside(x.path)) return error.unsafe_path; }
    try fs.make_path(dir);
    var n: usize = 0;
    for *x in z.items {
        const to = try place(fs, a, dir, x.path, x.kind, o.strip) ?? continue;
        defer mem.free(a, to);
        const f = try fs.open(to, .{
            .read = false, .write = true, .create = true, .truncate = true, .executable = x.executable
        });
        defer f.close(fs);
        var w = f.writer(fs);
        try z.write_to(x, w.writer());
        try w.flush();
        n += 1;
    }
    return n;
}

fn untar(fs: io.Io, a: mem.Allocator, src: io.Reader, dir: []const u8, o: UnpackOptions) !usize {
    var t = tar.Reader.init(a, src);
    defer t.deinit();
    try fs.make_path(dir);
    var n: usize = 0;
    while (t.next() catch |e| return if (n == 0 and e == error.bad_archive) error.unknown_format else e) |x| {
        if (!path.stays_inside(x.path)) return error.unsafe_path;
        const to = try place(fs, a, dir, x.path, x.kind, o.strip) ?? continue;
        defer mem.free(a, to);
        const f = try fs.open(to, .{
            .read = false, .write = true, .create = true, .truncate = true, .executable = x.executable
        });
        defer f.close(fs);
        var w = f.writer(fs);
        _ = try io.copy(t.reader(), w.writer());
        try w.flush();
        n += 1;
    }
    return n;
}

// 这一项放在哪，上面的文件夹先建好；文件夹自己、整个去掉了的是 null
fn place(fs: io.Io, a: mem.Allocator, dir: []const u8, p: []const u8, kind: tar.Kind, strip: u32) !?[]u8 {
    const to = path.join(a, dir, stripped(p, strip) ?? return null);
    errdefer mem.free(a, to);
    try fs.make_path(if (kind == .dir) to else path.parent(to));
    if (kind == .file) return to;
    mem.free(a, to);
    return null;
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

pub const PackOptions = struct {
    password: ?[]const u8 = null, // 只有 zip 有：AES-256；给了别的格式是 error.unsupported
};

/// 把 dir 打成 to：照扩展名 .zip、.tar、.tar.gz / .tgz、.tar.zst；别的是 error.unknown_format。整个写好了才换上（write_atomic）
@also_called("archive", "create", "zip_dir", "tar_dir", "make_archive")
pub fn pack(
    fs: io.Io,
    a: mem.Allocator,
    dir: []const u8,
    to: []const u8,
    skip: ?Fn(io.WalkEntry) bool = null,
    o: PackOptions = .{}
) !void {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const name = to.to_lower_ascii(al);
    const known = [_][]const u8{ ".zip", ".tar", ".tar.gz", ".tgz", ".tar.zst" };
    if (!known.any(|x| => name.ends_with(x))) return error.unknown_format;
    if (o.password != null and !name.ends_with(".zip")) return error.unsupported; // 悄悄不加口令更糟
    const names = try io.walk(fs, al, dir, skip); // 先列好：to 在 dir 里头时不把自己的临时文件也打进去
    var out = try io.AtomicFile.create(fs, a, to);
    defer out.deinit();
    var buf: [65536]u8 = undefined;
    if (name.ends_with(".zip")) {
        var w = io.BufferedWriter.init(out.writer(), &buf);
        try zip_up(fs, a, dir, names, w.writer(), .{ .password = o.password });
    } else if (name.ends_with(".tar")) {
        var w = io.BufferedWriter.init(out.writer(), &buf);
        try tar_up(fs, a, dir, names, w.writer());
    } else if (name.ends_with("zst")) {
        var z = zstd.Compressor.init(a, out.writer(), .{});
        defer z.deinit();
        try tar_up(fs, a, dir, names, z.writer());
        try z.finish();
    } else {
        var z = flate.Compressor.init(a, out.writer(), .{ .container = .gzip });
        defer z.deinit();
        try tar_up(fs, a, dir, names, z.writer());
        try z.finish();
    }
    return out.commit();
}

// 一个个打开，不整个放进内存
fn each_file(
    fs: io.Io, a: mem.Allocator, dir: []const u8, names: []const []const u8, f: Fn(Entry, io.File, u64) !void
) !void {
    for rel in names {
        const full = path.join(a, dir, rel);
        defer mem.free(a, full);
        const st = try fs.stat(full);
        if (st.is_dir) continue;
        const file = try fs.open(full);
        defer file.close(fs);
        try f(.{ .path = rel, .modified = st.modified_ns.div_floor(1_000_000_000) }, file, st.size);
    }
}

fn tar_up(fs: io.Io, a: mem.Allocator, dir: []const u8, names: []const []const u8, w: io.Writer) !void {
    var t = tar.Writer.init(a, w);
    defer t.deinit();
    var buf: [65536]u8 = undefined;
    try each_file(fs, a, dir, names, |e, f, size| => {
        try t.begin(e, size);
        while (t.left != 0) { // 打到一半变长了的只要原来那么多；变短了的 begin / finish 报 wrong_size
            const n = try f.read(fs, buf[0 .. #min(buf.len as u64, t.left) as usize]);
            if (n == 0) break;
            try t.write(buf[0..n]);
        }
    });
    try t.finish();
}

fn zip_up(
    fs: io.Io, a: mem.Allocator, dir: []const u8, names: []const []const u8, w: io.Writer, o: zip.WriteOptions
) !void {
    var z = zip.Writer.init(a, w, o);
    defer z.deinit();
    var buf: [65536]u8 = undefined;
    try each_file(fs, a, dir, names, |e, f, size| => {
        if (size < 1 << 20) { // 小的整个压：压不动的原样放
            const data = try f.read_all(fs, a);
            defer mem.free(a, data);
            return z.add(.{ ..e, .data });
        }
        try z.begin(e);
        while (true) {
            const n = try f.read(fs, &buf);
            if (n == 0) return;
            try z.write(buf[0..n]);
        }
    });
    try z.finish();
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
        const direct = tmp.file(a, fmt.alloc_print(a, $"direct-{ext}")); // 直接从文件解
        try #expect((try unpack_file(fs, testing.allocator(), to, direct, .{ .strip = 1 })) == 3);
        try #expect((try io.read_file(fs, a, path.join(a, direct, "深/层/a.txt"))) == long);
        try #expect((try fs.stat(path.join(a, direct, "empty"))).size == 0);
    }
    try io.write_file(fs, tmp.file(a, "plain.txt"), "not an archive ".repeat(a, 100));
    try #expect_error(
        error.unknown_format, unpack_file(fs, testing.allocator(), tmp.file(a, "plain.txt"), tmp.file(a, "no"))
    );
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
    // 从文件解 tar 是边读边写：停在那一项，它自己不写
    const es = [_]Entry{ .{ .path = "good.txt", .data = "1" }, .{ .path = "../bad.txt", .data = "2" } };
    try io.write_file(fs, tmp.file(a, "bad.tar"), tar.write(a, &es));
    try #expect_error(
        error.unsafe_path, unpack_file(fs, testing.allocator(), tmp.file(a, "bad.tar"), tmp.file(a, "out2"))
    );
    try #expect(!io.exists(fs, tmp.file(a, "bad.txt")) and !io.exists(fs, tmp.file(a, "out2/bad.txt")));
}

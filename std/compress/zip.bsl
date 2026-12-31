//*
zip 归档（PKWARE 的 APPNOTE）：读、写。

    const bytes = try zip.write(a, &.{ .{ .path = "pkg/a.txt", .data = text } });
    for e in try zip.read(a, bytes) { … e.path、e.kind、e.data … }
    const z = try zip.Archive.open(a, bytes);  z.read_file(a, "xl/workbook.xml")      // 只要其中一两个：别的不解

写：每项 deflate（压了不变小的原样放），名字是 UTF-8、记着可执行位和修改时间；多于 65535 项的带 zip64 的目录，
一项（或者整包）到 4 GiB 的报 error.too_large。读：从结尾的中央目录读起，
没说名字是 UTF-8 的（老的 Windows 压的）照整包的名字猜一种编码转过来：中文的是 GBK，猜不出的照规范当 cp437。
认 zip64（条目、偏移、大小超过 32 位的）；方法只有不压缩（0）和 deflate（8），加密的报 error.unsupported；每项核对 CRC-32。
和 tar 给一样的 Entry（std.compress.tar），解开包的地方一种写法。按 Python 的 zipfile 打的包对拍（testdata/sample.zip，tools/compress_fixtures.py 生成）

读出来的 data：不压缩的指着传进来的字节，deflate 的从 a 分配；path 从 a 分配。
会返回的错误：error.truncated、error.bad_archive（签名、长度不对）、error.unsupported（加密、别的压缩方法、分卷）、
error.checksum_mismatch，和 deflate 解压的错误（format.bsl）
*//

import std.core.mem;
import std.core.hash.{crc32};
import std.core.text.{first_invalid};
import std.core.text.charset;
import std.core.collections.{List};
import std.core.time.{DateTime};
import .tar.{Entry, Kind};
import .deflate.{compress};
import .inflate.{decompress};

const sig_local: u32 = 0x04034b50;
const sig_central: u32 = 0x02014b50;
const sig_end: u32 = 0x06054b50;
const sig_end64: u32 = 0x06064b50;
const sig_locator64: u32 = 0x07064b50;

/// 归档里的一项，内容还没解开（Archive.items）
pub const Member = struct {
    path: []const u8, // 同 Entry.path：目录不带末尾的 /
    kind: Kind = .file,
    size: u64 = 0, // 解开以后多大
    packed_size: u64 = 0,
    executable: bool = false,
    modified: i64 = 0, // Unix 秒；0 是没记
    crc: u32 = 0,
    method: u16 = 0,
    secret: bool = false, // 加密的：读它是 error.unsupported
    at: u64 = 0, // 本地头在哪
};

/// 只读目录，要哪一项再解哪一项：xlsx、docx、apk 里往往只要一两个文件，列目录更不用解。data 要一直活着
///
///     const z = try zip.Archive.open(a, bytes);
///     defer z.deinit();
///     for *x in z.items { io.println($"{fmt.bytes(x.size):>10}  {x.path}"); }
///     const sheet = try z.read_file(a, "xl/worksheets/sheet1.xml");
@also_called("ZipFile", "ZipArchive", "ZipReader")
pub const Archive = struct {
    a: mem.Allocator,
    data: []const u8,
    items: []const Member,

    pub fn open(a: mem.Allocator, data: []const u8) !Archive {
        return .{ .a, .data, .items = try members(a, data) };
    }

    pub fn deinit(self: *const Archive) void {
        for m in self.items { mem.free(self.a, m.path); }
        mem.free(self.a, self.items);
    }

    @also_called("get", "entry", "by_name")
    pub fn find(self: *const Archive, path: []const u8) ?*const Member {
        for *m in self.items { if (m.path == path) return m; }
        return null;
    }

    /// 解开一项（从 a 分配），核对校验和
    pub fn read(self: *const Archive, a: mem.Allocator, m: *const Member) ![]u8 {
        const got = try unpacked(a, self.data, m);
        return if (m.method == 0) mem.dupe(a, u8, got) else #const_cast(got);
    }

    /// 按名字解开一项；没有是 error.not_found
    pub fn read_file(self: *const Archive, a: mem.Allocator, path: []const u8) ![]u8 {
        return self.read(a, self.find(path) ?? return error.not_found);
    }
};

/// 整个归档一次解开
pub fn read(a: mem.Allocator, data: []const u8) ![]Entry {
    const all = try members(a, data);
    defer mem.free(a, all);
    var out = List(Entry).init(a);
    errdefer out.deinit();
    for *m in all {
        out.push(.{
            .path = m.path, .kind = m.kind, .executable = m.executable, .modified = m.modified,
            .data = if (m.kind == .dir) "" else try unpacked(a, data, m)
        });
    }
    return out.to_owned_slice();
}

// 一项的内容：没压缩的指着 data，压缩的从 a 分配
fn unpacked(a: mem.Allocator, data: []const u8, m: *const Member) ![]const u8 {
    if (m.kind == .dir) return "";
    if (m.secret) return error.unsupported;
    // 本地头：名字、扩展的长度可能和中央目录的不一样，按它自己的算数据从哪起
    const l = m.at as usize;
    if (m.at > data.len as u64 or l + 30 > data.len) return error.truncated;
    if (le(u32, data, l) != sig_local) return error.bad_archive;
    const body_at = l + 30 + (le(u16, data, l + 26) as usize) + (le(u16, data, l + 28) as usize);
    if (m.packed_size > (data.len - #min(body_at, data.len)) as u64) return error.truncated;
    const body = data[body_at .. body_at + (m.packed_size as usize)];
    const content: []const u8 = switch (m.method) {
        0 => body,
        8 => try decompress(a, body, .raw, #min(m.size, 1 << 28) as usize), // 写着的大小不全信：一口气最多先要 256 MiB
        else => return error.unsupported,
    };
    errdefer { if (m.method != 0) mem.free(a, content); }
    if (content.len as u64 != m.size) return error.bad_archive;
    if (crc32(content) != m.crc) return error.checksum_mismatch;
    return content;
}

// 中央目录里的每一项
fn members(a: mem.Allocator, data: []const u8) ![]Member {
    const dir = try find_directory(data);
    var out = List(Member).init(a);
    errdefer { for m in out.items { mem.free(a, m.path); } out.deinit(); }
    var old = List(usize).init(a); // 哪几项的名字不是 UTF-8
    defer old.deinit();
    var at = dir.offset;
    for _ in [0..dir.count) {
        if (at + 46 > data.len) return error.truncated;
        if (le(u32, data, at) != sig_central) return error.bad_archive;
        const made_by = (le(u16, data, at + 4) as usize);
        const flags = (le(u16, data, at + 8) as usize);
        const method = le(u16, data, at + 10);
        const stamp = le(u32, data, at + 12); // 低 16 位是时间，高 16 位是日期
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
        var name = data[name_at .. name_at + name_len];
        while (x + 4 <= extra_at + extra_len) {
            const id = (le(u16, data, x) as usize);
            const len = (le(u16, data, x + 2) as usize);
            // 另外写着一份 UTF-8 的名字（Info-ZIP、7-Zip、WinRAR 写的）：和这个名字对得上才算
            if (id == 0x7075
                    and len > 5
                    and x + 4 + len <= extra_at + extra_len
                    and le(u32, data, x + 5) == crc32(name))
                name = data[x + 9 .. x + 4 + len];
            if (id == 1) {
                var f = x + 4;
                if (size == 0xffffffff) { size = le(u64, data, f); f += 8; }
                if (packed_size == 0xffffffff) { packed_size = le(u64, data, f); f += 8; }
                if (local == 0xffffffff) { local = le(u64, data, f); f += 8; }
            }
            x += 4 + len;
        }
        at = next;
        const is_dir = name.len > 0 and name[^1] == '/';
        while (name.len > 0 and name[^1] == '/') name = name[0..^1];
        // Unix 上打的（made_by 的高字节是 3）：外部属性的高 16 位是 mode
        const unix = (made_by >> 8) == 3;
        if (flags & 0x800 == 0 and first_invalid(name) != null) old.push(out.items.len);
        out.push(.{
            .path = mem.dupe(a, u8, name), .kind = if (is_dir) .dir else .file,
            .size = if (is_dir) 0 else size, .packed_size = if (is_dir) 0 else packed_size,
            .executable = !is_dir and unix and ((attrs >> 16) & 0o111) != 0,
            .modified = written_at(data, extra_at, extra_len) ?? dos_time(stamp),
            .crc, .method, .secret = flags & 1 != 0, .at = local
        });
    }
    if (old.items.len != 0) rename(a, out.items, old.items);
    return out.to_owned_slice();
}

// 名字不是 UTF-8 的那几项：合在一起猜一种编码（一个名字太短，猜不准），都照它转
fn rename(a: mem.Allocator, all: []Member, which: []const usize) void {
    var names = List(u8).init(a);
    defer names.deinit();
    for i in which { names.append_slice(all[i].path); names.push('\n'); }
    const from = charset.guess(names.items);
    for i in which {
        const now = charset.decode(a, all[i].path, if (from == .windows_1252) .ibm437 else from);
        mem.free(a, all[i].path);
        all[i].path = now;
    }
}

// 扩展字段里的 Unix 时间（id 0x5455，标志的最低位是有修改时间）；没有是 null
fn written_at(data: []const u8, from: usize, len: usize) ?i64 {
    var at = from;
    while (at + 4 <= from + len) {
        const size = le(u16, data, at + 2) as usize;
        if (le(u16, data, at) == 0x5455 and size >= 5 and at + 9 <= from + len and data[at + 4] & 1 != 0)
            return le(i32, data, at + 5) as i64;
        at += 4 + size;
    }
    return null;
}

// DOS 的时间：两秒一格，没有时区（当 UTC 看）；没写、写错了的是 0
fn dos_time(stamp: u32) i64 {
    const day = stamp >> 16;
    const t = DateTime{
        .year = 1980 + (day >> 9) as i32, .month = (day >> 5 & 15) as u8, .day = (day & 31) as u8,
        .hour = (stamp >> 11 & 31) as u8, .minute = (stamp >> 5 & 63) as u8, .second = (stamp & 31) as u8 * 2
    };
    if (t.month < 1 or t.month > 12 or t.day < 1 or day == 0x21) return 0; // 1980-01-01：没记时间的都写它
    return t.to_unix();
}

fn to_dos(modified: i64) u32 {
    if (modified < 315532800) return 0x21 << 16; // 1980 年以前的写不了
    const t = DateTime.from_unix(modified);
    const day = ((t.year - 1980) as u32) << 9 | (t.month as u32) << 5 | t.day as u32;
    return day << 16 | (t.hour as u32) << 11 | (t.minute as u32) << 5 | (t.second / 2) as u32;
}

// ---------------------------------------------------------------- 写

pub const WriteOptions = struct { level: u8 = 6 }; // 0（不压缩）～ 9（最慢、最小）

pub fn write(a: mem.Allocator, entries: []const Entry, o: WriteOptions = .{}) ![]u8 {
    var out = List(u8).init(a);
    errdefer out.deinit();
    var dir = List(u8).init(a); // 中央目录：和正文一起攒，最后接上
    defer dir.deinit();
    for *e in entries {
        const at = out.len();
        var room = mem.Arena.init(a); // 压好的只到抄进 out 为止
        defer room.deinit();
        const folder = e.kind == .dir;
        const data: []const u8 = if (folder) "" else e.data;
        const small = if (data.len < 16 or o.level == 0) data
            else try compress(room.allocator(), data, .{ .level = o.level, .container = .raw });
        const shrunk = small.len < data.len;
        const body = if (shrunk) small else data;
        if (#max(data.len, at + body.len) >= 0xffff_ffff) return error.too_large;
        const name_len = e.path.len + (if (folder and !e.path.ends_with("/")) 1 else 0) as usize;
        if (name_len > 0xffff) return error.too_large;
        const mode: u32 = if (folder) 0o040755 else if (e.executable) 0o100755 else 0o100644;
        put(&dir, u32, sig_central);
        put(&dir, u16, 3 << 8 | 20); // Unix 上打的
        for w, first in [_]*List(u8){ &out, &dir }, [_]bool{ true, false } {
            if (first) put(w, u32, sig_local);
            put(w, u16, 20); // 读它要的版本：2.0（deflate、文件夹）
            put(w, u16, 0x800); // 名字是 UTF-8
            put(w, u16, if (shrunk) 8 else 0);
            put(w, u32, to_dos(e.modified));
            put(w, u32, crc32(data));
            put(w, u32, body.len as u32);
            put(w, u32, data.len as u32);
            put(w, u16, name_len as u16);
            put(w, u16, if (e.modified != 0) 9 else 0); // 扩展字段：Unix 时间
        }
        put(&dir, u16, 0); // 注释
        put(&dir, u16, 0); // 分卷
        put(&dir, u16, 0);
        put(&dir, u32, mode << 16 | if (folder) 0x10 else 0);
        put(&dir, u32, at as u32);
        for w in [_]*List(u8){ &out, &dir } {
            w.append_slice(e.path);
            if (name_len != e.path.len) w.push('/');
            if (e.modified == 0) continue;
            put(w, u16, 0x5455);
            put(w, u16, 5);
            w.push(1);
            put(w, u32, #trunc(u32, #bit_cast(u64, e.modified)));
        }
        out.append_slice(body);
    }
    const start = out.len();
    if (start + dir.len() >= 0xffff_ffff) return error.too_large;
    out.append_slice(dir.items);
    if (entries.len >= 0xffff) { // 项数 16 位放不下：zip64 的结尾
        const at = out.len();
        put(&out, u32, sig_end64);
        put(&out, u64, 44);
        put(&out, u16, 3 << 8 | 45);
        put(&out, u16, 45);
        put(&out, u64, 0); // 两个 u32 的分卷号
        put(&out, u64, entries.len as u64);
        put(&out, u64, entries.len as u64);
        put(&out, u64, dir.len() as u64);
        put(&out, u64, start as u64);
        put(&out, u32, sig_locator64);
        put(&out, u32, 0);
        put(&out, u64, at as u64);
        put(&out, u32, 1);
    }
    const n = #min(entries.len, 0xffff) as u16;
    put(&out, u32, sig_end);
    put(&out, u32, 0); // 分卷
    put(&out, u16, n);
    put(&out, u16, n);
    put(&out, u32, dir.len() as u32);
    put(&out, u32, start as u32);
    put(&out, u16, 0); // 注释
    return out.to_owned_slice();
}

fn put(w: *List(u8), T: type, v: T) void {
    var b: [#size_of(T)]u8 = undefined;
    mem.set_int_at(T, &b, 0, v, .little);
    w.append_slice(&b);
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
        const end64 = le(u64, data, at - 20 + 8) as usize;
        if (end64 + 56 > data.len or le(u32, data, end64) != sig_end64) return error.bad_archive;
        count = le(u64, data, end64 + 32);
        offset = le(u64, data, end64 + 48);
    }
    if (offset > data.len as u64) return error.truncated;
    return .{ .offset = offset as usize, .count };
}

// 小端的一个 T（宽度跟着类型）
fn le(T: type, b: []const u8, at: usize) T {
    return mem.int_at(T, b, at, .little);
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

test "zip：先读目录、要哪一项再解哪一项；没有的、是目录的、改坏了的" {
    const a = testing.allocator();
    const text = "一段会重复的字 ".repeat(a, 200);
    defer mem.free(a, text);
    const bytes = try write(a, &.{
        .{ .path = "xl", .kind = .dir },
        .{ .path = "xl/book.xml", .data = text },
        .{ .path = "raw.bin", .data = "\x01\x02" }
    });
    defer mem.free(a, bytes);
    const z = try Archive.open(a, bytes);
    defer z.deinit();
    try #expect(z.items.len == 3 and z.find("xl").!.kind == .dir and z.find("nope") == null);
    const m = z.find("xl/book.xml").!;
    try #expect(m.size == text.len as u64 and m.packed_size < m.size and m.method == 8);
    const got = try z.read(a, m);
    defer mem.free(a, got);
    try #expect(got == text);
    const raw = try z.read_file(a, "raw.bin");
    defer mem.free(a, raw);
    try #expect(raw == "\x01\x02");
    try #expect_error(error.not_found, z.read_file(a, "nope"));
    bytes[bytes.index_of("raw.bin").! + 7] ^= 1; // 内容改坏了：目录照读，读它才报
    const bad = try Archive.open(a, bytes);
    defer bad.deinit();
    try #expect_error(error.checksum_mismatch, bad.read_file(a, "raw.bin"));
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

test "zip：写了再读回来一样——文件夹、可执行位、时间、中文名字、压不动的原样放；一项都没有的；太多项的走 zip64" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const text = "一样的话说很多遍。".repeat(a, 300);
    const es = [_]Entry{
        .{ .path = "pkg", .kind = .dir, .modified = 1_800_000_001 },
        .{ .path = "pkg/跑.sh", .data = "#!/bin/sh\n", .executable = true },
        .{ .path = "pkg/长.txt", .data = text, .modified = 1_798_640_983 }, .{ .path = "空", .data = "" }
    };
    const bytes = try write(a, &es);
    try #expect(bytes.len < 1200);
    const back = try read(a, bytes);
    try #expect(back.len == es.len);
    for *x, *y in back, &es {
        try #expect(x.path == y.path
            and x.kind == y.kind
            and x.data == y.data
            and x.executable == y.executable
            and x.modified == y.modified);
    }
    try #expect((try read(a, try write(a, &.{}))).len == 0);
    const many = mem.alloc(a, Entry, 65540);
    for *x in many { x.* = .{ .path = "x" }; }
    try #expect((try read(a, try write(a, many, .{ .level = 0 }))).len == many.len);
}

test "没说是 UTF-8 的名字：中文的照 GBK，西文的照 cp437；另写着一份的用那份" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    for t in [_][3][]const u8{
        .{ "\xb1\xa8\xb1\xed/2026\xc4\xea\xd4\xa4\xcb\xe3.xlsx", "\xcb\xb5\xc3\xf7.txt", "报表/2026年预算.xlsx" },
        .{ "caf\x82.txt", "a.txt", "café.txt" }
    } {
        const bytes = try write(a, &.{ .{ .path = t[0], .data = "1" }, .{ .path = t[1], .data = "2" } });
        for i in [0 .. bytes.len - 4) { if (le(u32, bytes, i) == sig_central) bytes[i + 9] &= 0xf7; } // 去掉“名字是 UTF-8”
        const es = try read(a, bytes);
        try #expect(es[0].path == t[2] and es[1].path == if (t[1] == "a.txt") "a.txt" else "说明.txt");
    }
}

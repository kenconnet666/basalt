//*
zip 归档（PKWARE 的 APPNOTE）：读、写。

    const bytes = try zip.write(a, &.{ .{ .path = "pkg/a.txt", .data = text } });
    for e in try zip.read(a, bytes) { … e.path、e.kind、e.data … }
    const z = try zip.Archive.open(a, bytes);  z.read_file(a, "xl/workbook.xml")      // 只要其中一两个：别的不解

写：每项 deflate（压了不变小的原样放），名字是 UTF-8、记着可执行位和修改时间；多于 65535 项的、一项或者整包到 4 GiB 的带 zip64。
边写边出用 zip.Writer（和 tar.Writer 一个样子）。读：从结尾的中央目录读起，
没说名字是 UTF-8 的（老的 Windows 压的）照整包的名字猜一种编码转过来：中文的是 GBK，猜不出的照规范当 cp437。
认 zip64（条目、偏移、大小超过 32 位的）；方法只有不压缩（0）和 deflate（8）；每项核对 CRC-32。
和 tar 给一样的 Entry（std.compress.tar），解开包的地方一种写法。按 Python 的 zipfile 打的包对拍（testdata/sample.zip，tools/compress_fixtures.py 生成）

带口令的（zip_lock.bsl）：`zip.read(a, bytes, .{ .password = "…" })`，7-Zip、WinRAR 的 AES 和老的 ZipCrypto 都认；没给是
error.needs_password，不对是 error.wrong_password。写 `zip.write(a, entries, .{ .password = "…" })`，只用 AES-256——名字照样看得见。
Windows 资源管理器打不开 AES 的，要对方用 7-Zip 这些。

读出来的 data：不压缩的指着传进来的字节，deflate 的从 a 分配；path 从 a 分配。
会返回的错误：error.truncated、error.bad_archive（签名、长度不对）、error.unsupported（别的压缩方法、分卷）、
error.checksum_mismatch，和 deflate 解压的错误（format.bsl）
*//

import std.core.mem;
import std.core.hash.{crc32, crc32_update};
import std.core.io;
import std.core.text.{first_invalid};
import std.core.text.charset;
import std.core.collections.{List};
import std.core.time.{DateTime};
pub import .tar.{Entry, Kind};
import .deflate.{Compressor, compress};
import .inflate.{Decompressor, decompress};
import .zip_lock.{Lock, Locking, Unlocked, aes_extra, aes_method};

const sig_local: u32 = 0x04034b50;
const sig_central: u32 = 0x02014b50;
const sig_end: u32 = 0x06054b50;
const sig_end64: u32 = 0x06064b50;
const sig_locator64: u32 = 0x07064b50;

pub const ReadOptions = struct { password: ?[]const u8 = null };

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
    lock: Lock = .none, // 带口令的是怎么锁的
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
    password: ?[]const u8 = null,

    pub fn open(a: mem.Allocator, data: []const u8, o: ReadOptions = .{}) !Archive {
        return .{ .a, .data, .items = try members(a, data), .password = o.password };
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
        const got = try unpacked(a, self.data, m, self.password);
        return if (m.method == 0 and m.lock == .none) mem.dupe(a, u8, got) else #const_cast(got);
    }

    /// 解开一项、边解边写进 w：几个 GB 的不整个放进内存。长度、校验和最后才核对（不对时 w 里已经写了）
    @also_called("copy_to", "extract_to", "stream")
    pub fn write_to(self: *const Archive, m: *const Member, w: io.Writer) !void {
        if (m.kind == .dir) return;
        var src = try Unlocked.open(try body_of(self.data, m), m.lock, self.password);
        var inflate: ?Decompressor = if (m.method == 0) null
            else if (m.lock == .none) Decompressor.from_bytes(self.a, src.rest, .raw)
            else Decompressor.init(self.a, &src as io.Reader, .raw);
        defer if (inflate) |*d| d.deinit();
        var crc: u32 = 0;
        var size: u64 = 0;
        var buf: [32768]u8 = undefined;
        while (true) {
            const n = if (inflate) |*d| d.read(&buf) catch |e| return d.failure ?? e else try src.read(&buf);
            if (n == 0) break;
            crc = crc32_update(crc, buf[0..n]);
            size += n as u64;
            try w.write(buf[0..n]);
        }
        if (size != m.size) return error.bad_archive;
        if (!right(m, crc)) return error.checksum_mismatch;
    }

    /// 先试一下口令对不对（看头一个锁着的）：要往磁盘上解的，写第一个文件以前问
    pub fn check_password(self: *const Archive) !void {
        for *m in self.items {
            if (m.lock == .none or m.kind == .dir) continue;
            _ = try Unlocked.open(try body_of(self.data, m), m.lock, self.password);
            return;
        }
    }

    /// 按名字解开一项；没有是 error.not_found
    pub fn read_file(self: *const Archive, a: mem.Allocator, path: []const u8) ![]u8 {
        return self.read(a, self.find(path) ?? return error.not_found);
    }
};

/// 整个归档一次解开
pub fn read(a: mem.Allocator, data: []const u8, o: ReadOptions = .{}) ![]Entry {
    const all = try members(a, data);
    defer mem.free(a, all);
    var out = List(Entry).init(a);
    errdefer { // 解到一半不成：名字、解好了的都放掉
        for e, *m in out.items, all[0..out.len()] {
            if (m.kind == .file and (m.method != 0 or m.lock != .none)) mem.free(a, e.data);
        }
        for *m in all { mem.free(a, m.path); }
        out.deinit();
    }
    for *m in all {
        out.push(.{
            .path = m.path, .kind = m.kind, .executable = m.executable, .modified = m.modified,
            .data = if (m.kind == .dir) "" else try unpacked(a, data, m, o.password)
        });
    }
    return out.to_owned_slice();
}

// 一项的内容：没压缩、没加口令的指着 data，别的从 a 分配
fn unpacked(a: mem.Allocator, data: []const u8, m: *const Member, password: ?[]const u8) ![]const u8 {
    if (m.kind == .dir) return "";
    var src = try Unlocked.open(try body_of(data, m), m.lock, password);
    if (m.lock == .none) return checked(a, m, src.rest);
    const plain = mem.alloc(a, u8, src.rest.len);
    _ = src.read(plain) catch unreachable;
    if (m.method == 0) {
        errdefer mem.free(a, plain);
        return checked(a, m, plain);
    }
    defer mem.free(a, plain);
    // 老办法核对口令只有一个字节：二百五十六回里有一回对不上的也放过去，解出来就是乱的
    return checked(a, m, plain) catch |e| return if (m.lock is .old) error.wrong_password else e;
}

// body 解压好、核对过；没压缩的就是 body
fn checked(a: mem.Allocator, m: *const Member, body: []const u8) ![]const u8 {
    // 写着的大小不全信：一口气最多先要 256 MiB
    const content: []const u8 = if (m.method == 0) body
        else try decompress(a, body, .raw, #min(m.size, 1 << 28) as usize);
    errdefer { if (m.method != 0) mem.free(a, content); }
    if (content.len as u64 != m.size) return error.bad_archive;
    if (!right(m, crc32(content))) return error.checksum_mismatch;
    return content;
}

// AE-2 的不写校验和（会漏出短内容是什么），靠 HMAC
fn right(m: *const Member, crc: u32) bool { return crc == m.crc or m.crc == 0 and m.lock is .aes; }

// 压着的那一段；别的压缩方法是 unsupported
fn body_of(data: []const u8, m: *const Member) ![]const u8 {
    if (m.method not in .{ 0, 8 }) return error.unsupported;
    // 本地头：名字、扩展的长度可能和中央目录的不一样，按它自己的算数据从哪起
    const l = m.at as usize;
    if (m.at > data.len as u64 or l + 30 > data.len) return error.truncated;
    if (le(u32, data, l) != sig_local) return error.bad_archive;
    const body_at = l + 30 + (le(u16, data, l + 26) as usize) + (le(u16, data, l + 28) as usize);
    if (m.packed_size > (data.len - #min(body_at, data.len)) as u64) return error.truncated;
    return data[body_at .. body_at + (m.packed_size as usize)];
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
        var method = le(u16, data, at + 10);
        const stamp = le(u32, data, at + 12); // 低 16 位是时间，高 16 位是日期
        const crc = le(u32, data, at + 16);
        // 核对口令的那个字节：大小写在后面的（边写边出的）拿时间，不然拿校验和
        var lock: Lock = if (flags & 1 == 0) .none else if (flags & 0x40 != 0) .other
            else .{ .old = if (flags & 8 != 0) #trunc(u8, stamp >> 8) else (crc >> 24) as u8 };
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
            if (id == aes_extra and method == aes_method and len >= 7 and x + 4 + len <= extra_at + extra_len) {
                method = le(u16, data, x + 9);
                lock = if (data[x + 8] in [1..3]) .{ .aes = data[x + 8] } else .other;
            }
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
            .crc, .method, .lock, .at = local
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

pub const WriteOptions = struct {
    level: u8 = 6, // 0（不压缩）～ 9（最慢、最小）
    password: ?[]const u8 = null, // 加口令：AES-256（WinZip 的 AE-2），内容锁着，名字、大小照样看得见
};

/// 整份写在内存里
pub fn write(a: mem.Allocator, entries: []const Entry, o: WriteOptions = .{}) ![]u8 {
    var out = List(u8).init(a);
    errdefer out.deinit();
    var z = Writer.init(a, out.writer(), o);
    defer z.deinit();
    for e in entries { try z.add(e); }
    try z.finish();
    return out.to_owned_slice();
}

/// 一项项地写，边写边出：几个 GB 的、发给浏览器下载的不用先攒在内存里。
///
///     var z = zip.Writer.init(a, res.writer(), .{});
///     defer z.deinit();
///     try z.add(.{ .path = "说明.txt", .data = text });
///     try z.begin(.{ .path = "全部.csv" });               // 接着往 z.writer() 里写，多长都行，下一项开始时收尾
///     try db.export(z.writer());
///     try z.finish();                                     // 目录在最后：漏了它就不是 zip
@also_called("ZipWriter", "ZipOutputStream", "ZipBuilder", "Builder")
pub const Writer = struct {
    a: mem.Allocator,
    dst: io.Writer,
    o: WriteOptions,
    at: u64 = 0, // 写到第几个字节
    count: u64 = 0,
    dir: List(u8), // 中央目录：攒着，最后写
    head: List(u8), // 正在拼的头
    // 正写着的一项（begin 开的）
    entry: Record = .{},
    name: List(u8),
    opened: bool = false,
    squeeze: ?*Squeeze = null,
    locking: ?Locking = null, // 正写着的这一项的

    // 压缩器和它写到哪：压好的经这里数着字节写出去
    const Squeeze = struct {
        c: Compressor,
        z: *Writer,

        pub fn write(self: *Squeeze, bytes: []const u8) !void { return self.z.content(bytes); }
        pub fn flush(self: *Squeeze) !void { _ = self; }
    };

    pub fn init(a: mem.Allocator, dst: io.Writer, o: WriteOptions = .{}) Writer {
        return .{ .a, .dst, .o, .dir = .init(a), .head = .init(a), .name = .init(a) };
    }

    @arena // 只放内存
    pub fn deinit(self: *Writer) void {
        self.dir.deinit();
        self.head.deinit();
        self.name.deinit();
        self.drop();
    }

    fn drop(self: *Writer) void {
        const c = self.squeeze ?? return;
        c.c.deinit();
        mem.destroy(self.a, c);
        self.squeeze = null;
    }

    /// 一项，内容就是 e.data。压了不变小的原样放
    pub fn add(self: *Writer, e: Entry) !void {
        try self.close();
        var room = mem.Arena.init(self.a); // 压好的只到写出去为止
        defer room.deinit();
        const data: []const u8 = if (e.kind == .dir) "" else e.data;
        const small = if (data.len < 16 or self.o.level == 0) data
            else try compress(room.allocator(), data, .{ .level = self.o.level, .container = .raw });
        const shrunk = small.len < data.len;
        const body = if (shrunk) small else data;
        try self.take_name(e);
        var r = Record.of(e, self.at, self.o.password != null);
        r.method = if (shrunk) 8 else 0;
        r.crc = crc32(data);
        r.size = data.len as u64;
        r.packed_size = (body.len + if (r.locked) Locking.extra else 0) as u64;
        try self.write_head(&r);
        try self.content(body);
        try self.seal();
        self.keep(&r);
    }

    /// 开始一项（e.data 不看），接着往 writer() 里写，写多少都行；下一项、finish 时收尾
    pub fn begin(self: *Writer, e: Entry) !void {
        try self.close();
        try self.take_name(e);
        self.entry = Record.of(e, self.at, self.o.password != null);
        self.entry.later = true; // 大小、校验和写在内容后面
        self.entry.method = if (self.o.level == 0) 0 else 8;
        try self.write_head(&self.entry);
        self.opened = true;
        if (self.o.level == 0) return;
        const c = mem.create(self.a, Squeeze);
        c.z = self;
        c.c = Compressor.init(self.a, c as io.Writer, .{ .level = self.o.level, .container = .raw });
        self.squeeze = c;
    }

    pub fn writer(self: *Writer) io.Writer { return self as io.Writer; }

    /// 接在 begin 开的那一项后面
    pub fn write(self: *Writer, bytes: []const u8) !void {
        if (!self.opened) return error.no_entry; // 先 begin
        self.entry.crc = crc32_update(self.entry.crc, bytes);
        self.entry.size += bytes.len as u64;
        if (self.squeeze) |c| try c.c.write(bytes) else try self.content(bytes);
    }

    pub fn flush(self: *Writer) !void { return self.dst.flush(); }

    /// 写完了：目录写在最后，再让底下的 flush
    pub fn finish(self: *Writer) !void {
        try self.close();
        const start = self.at;
        try self.out(self.dir.items);
        const size = self.at - start;
        self.head.clear();
        const w = &self.head;
        if (self.count >= 0xffff or start >= big or size >= big) {
            put(w, u32, sig_end64);
            put(w, u64, 44);
            put(w, u16, 3 << 8 | 45);
            put(w, u16, 45);
            put(w, u64, 0); // 两个 u32 的分卷号
            put(w, u64, self.count);
            put(w, u64, self.count);
            put(w, u64, size);
            put(w, u64, start);
            put(w, u32, sig_locator64);
            put(w, u32, 0);
            put(w, u64, start + size);
            put(w, u32, 1);
        }
        const n = #min(self.count, 0xffff) as u16;
        put(w, u32, sig_end);
        put(w, u32, 0); // 分卷
        put(w, u16, n);
        put(w, u16, n);
        put(w, u32, #min(size, big) as u32);
        put(w, u32, #min(start, big) as u32);
        put(w, u16, 0); // 注释
        try self.out(w.items);
        try self.dst.flush();
    }

    // begin 开的那一项收尾：压缩的收好，大小和校验和写在后面
    fn close(self: *Writer) !void {
        if (!self.opened) return;
        self.opened = false;
        if (self.squeeze) |c| { try c.c.finish(); self.drop(); }
        try self.seal();
        const r = &self.entry;
        r.packed_size = self.at - r.data_at;
        self.head.clear();
        put(&self.head, u32, sig_descriptor);
        put(&self.head, u32, r.told_crc());
        if (r.wide()) { put(&self.head, u64, r.packed_size); put(&self.head, u64, r.size); } else {
            put(&self.head, u32, r.packed_size as u32);
            put(&self.head, u32, r.size as u32);
        }
        try self.out(self.head.items);
        self.keep(r);
    }

    fn out(self: *Writer, bytes: []const u8) !void {
        try self.dst.write(bytes);
        self.at += bytes.len as u64;
    }

    // 一项的内容：要加口令的在这里锁上
    fn content(self: *Writer, bytes: []const u8) !void {
        const l = if (self.locking) |*l| l else return self.out(bytes);
        var buf: [4096]u8 = undefined;
        var rest = bytes;
        while (rest.len != 0) {
            const n = #min(rest.len, buf.len);
            l.xor(&buf, rest[0..n]);
            try self.out(buf[0..n]);
            rest = rest[n..];
        }
    }

    fn seal(self: *Writer) !void {
        if (self.locking) |*l| try self.out(&l.tail());
        self.locking = null;
    }

    fn take_name(self: *Writer, e: Entry) !void {
        self.name.clear();
        self.name.append_slice(e.path);
        if (e.kind == .dir and !e.path.ends_with("/")) self.name.push('/');
        if (self.name.len() > 0xffff) return error.too_large;
    }

    fn write_head(self: *Writer, r: *Record) !void {
        const w = &self.head;
        w.clear();
        put(w, u32, sig_local);
        r.put_fixed(w, self.name.len(), true);
        w.append_slice(self.name.items);
        r.put_extra(w, true);
        try self.out(w.items);
        r.data_at = self.at;
        if (!r.locked) return;
        const l = Locking.init(self.o.password.!);
        try self.out(&l.head());
        self.locking = l;
    }

    // 记进中央目录
    fn keep(self: *Writer, r: *const Record) void {
        self.count += 1;
        const w = &self.dir;
        put(w, u32, sig_central);
        put(w, u16, 3 << 8 | 20); // Unix 上打的
        r.put_fixed(w, self.name.len(), false);
        put(w, u16, 0); // 注释
        put(w, u16, 0); // 分卷
        put(w, u16, 0);
        put(w, u32, r.mode << 16 | if (r.folder) 0x10 else 0);
        put(w, u32, #min(r.at, big) as u32);
        w.append_slice(self.name.items);
        r.put_extra(w, false);
    }
};

const big: u64 = 0xffff_ffff; // 32 位放不下的写这个，真的数在 zip64 的扩展字段里
const sig_descriptor: u32 = 0x08074b50;

// 头里那几样：本地头和中央目录各写一遍
const Record = struct {
    at: u64 = 0, // 本地头在哪
    data_at: u64 = 0,
    size: u64 = 0,
    packed_size: u64 = 0,
    crc: u32 = 0,
    method: u16 = 0,
    modified: i64 = 0,
    mode: u32 = 0,
    folder: bool = false,
    locked: bool = false,
    later: bool = false, // 大小、校验和写在内容后面（写头的时候还不知道）

    fn of(e: Entry, at: u64, secret: bool) Record {
        const folder = e.kind == .dir;
        const mode: u32 = if (folder) 0o040755 else if (e.executable) 0o100755 else 0o100644;
        return .{ .at, .modified = e.modified, .mode, .folder, .locked = secret and !folder };
    }

    // 加了口令的不写校验和（AE-2）
    fn told_crc(self: *const Record) u32 { return if (self.locked) 0 else self.crc; }

    fn wide(self: *const Record) bool { return self.size >= big or self.packed_size >= big; }

    fn put_fixed(self: *const Record, w: *List(u8), name_len: usize, local: bool) void {
        const known = !(local and self.later);
        put(w, u16, if (self.wide() or (!local and self.at >= big)) 45 else if (self.locked) 51 else 20); // 读它要的版本：2.0（deflate、文件夹）、4.5（zip64）
        put(w, u16, 0x800 | (if (self.later) 8 else 0) | if (self.locked) 1 else 0); // 名字是 UTF-8
        put(w, u16, if (self.locked) aes_method else self.method);
        put(w, u32, to_dos(self.modified));
        put(w, u32, if (known) self.told_crc() else 0);
        put(w, u32, if (!known) 0 else if (local and self.wide()) big as u32 else #min(self.packed_size, big) as u32);
        put(w, u32, if (!known) 0 else if (local and self.wide()) big as u32 else #min(self.size, big) as u32);
        put(w, u16, name_len as u16);
        const at = w.len();
        self.put_extra(w, local);
        const n = w.len() - at;
        w.truncate(at);
        put(w, u16, n as u16);
    }

    // 扩展字段：Unix 时间；放不下的大小、位置（zip64，本地头里两个大小要一起写）
    fn put_extra(self: *const Record, w: *List(u8), local: bool) void {
        if (self.modified != 0) {
            put(w, u16, 0x5455);
            put(w, u16, 5);
            w.push(1);
            put(w, u32, #trunc(u32, #bit_cast(u64, self.modified)));
        }
        if (self.locked) {
            put(w, u16, aes_extra);
            put(w, u16, 7);
            put(w, u16, 2); // AE-2
            w.append_slice("AE");
            w.push(3); // 256 位
            put(w, u16, self.method);
        }
        if (local and (self.later or !self.wide())) return;
        const all = [_]bool{ local or self.size >= big, local or self.packed_size >= big, !local and self.at >= big };
        const n = all[0] as u16 + all[1] as u16 + all[2] as u16;
        if (n == 0) return;
        put(w, u16, 1);
        put(w, u16, n * 8);
        for has, v in all, [_]u64{ self.size, self.packed_size, self.at } { if (has) put(w, u64, v); }
    }
};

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

test "边写边出：不知道多长的、不压缩的、文件夹；没 begin 就写、漏了 finish" {
    const a = testing.allocator();
    for level in [_]u8{ 6, 0 } {
        var out = List(u8).init(a);
        defer out.deinit();
        var z = Writer.init(a, out.writer(), .{ .level });
        defer z.deinit();
        try #expect_error(error.no_entry, z.write("x"));
        try z.add(.{ .path = "说明.txt", .data = "短", .modified = 1_700_000_001 });
        try z.begin(.{ .path = "长.csv", .executable = true, .modified = 1_700_000_001 });
        for i in [0..5000) { try z.writer().print($"{i},行\n"); }
        try z.add(.{ .path = "空夹", .kind = .dir });
        try z.begin(.{ .path = "空的" });
        try #expect_error(error.bad_archive, Archive.open(a, out.items));
        try z.finish();
        var arena = mem.Arena.init(a);
        defer arena.deinit();
        const got = try Archive.open(arena.allocator(), out.items);
        defer got.deinit();
        try #expect(got.items.len == 4
            and got.items[2].kind == .dir
            and got.items[1].executable
            and got.items[1].modified == 1_700_000_001);
        const long = try got.read_file(arena.allocator(), "长.csv");
        try #expect(long.starts_with("0,行\n1,行\n")
            and long.ends_with("4999,行\n")
            and got.items[1].size == long.len as u64);
        try #expect((got.items[1].packed_size < got.items[1].size) == (level != 0));
        var again = List(u8).init(arena.allocator());
        for *x in got.items { try got.write_to(x, again.writer()); }
        try #expect(again.items.len == long.len + "短".len and again.items["短".len..] == long);
        try #expect((try got.read_file(arena.allocator(), "空的")).len == 0
            and try got.read_file(arena.allocator(), "说明.txt") == "短");
    }
}

test "带口令的：写了读得回来（整块写、边写边出），没给口令、口令不对、改了一个字节的都说得出" {
    const a = testing.allocator();
    const text = "一段会重复的字 ".repeat(a, 2000);
    defer mem.free(a, text);
    var out = List(u8).init(a);
    defer out.deinit();
    var z = Writer.init(a, out.writer(), .{ .password = "口令 abc" });
    defer z.deinit();
    try z.add(.{ .path = "a.txt", .data = text });
    try z.add(.{ .path = "empty", .data = "" });
    try z.add(.{ .path = "dir", .kind = .dir });
    try z.begin(.{ .path = "b.txt" });
    for i in [0 as usize .. text.len.div_ceil(1000)) { try z.write(text[i * 1000 .. #min((i + 1) * 1000, text.len)]); }
    try z.finish();
    const all = try read(a, out.items, .{ .password = "口令 abc" });
    defer { for e in all { mem.free(a, e.path); mem.free(a, e.data); } mem.free(a, all); }
    try #expect(all.len == 4 and all[0].data.eql(text) and all[1].data.len == 0 and all[3].data.eql(text));
    try #expect(out.items.index_of("一段会重复") == null);
    try #expect_error(error.needs_password, read(a, out.items));
    try #expect_error(error.wrong_password, read(a, out.items, .{ .password = "口令 abd" }));
    const ar = try Archive.open(a, out.items, .{ .password = "口令 abc" });
    defer ar.deinit();
    try ar.check_password();
    var got = List(u8).init(a);
    defer got.deinit();
    try ar.write_to(ar.find("b.txt").!, got.writer());
    try #expect(got.items.eql(text));
    const at = out.items.index_of("a.txt").! + 60; // 密文里的一个字节
    out.items[at] ^= 1;
    try #expect_error(error.authentication_failed, ar.read_file(a, "a.txt"));
}

// 每三个字节改一处：前两个是哪里、后一个改成什么
fuzz "zip：改坏了的包（带不带口令的都有）不崩" |data| {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const word: ?[]const u8 = if (data.len % 2 == 0) "pw" else null;
    const bytes = try write(a, &.{
        .{ .path = "a/b.txt", .data = "the same words again and again and again and again" },
        .{ .path = "a", .kind = .dir },
        .{ .path = "c", .data = "raw", .modified = 1_700_000_000 }
    }, .{ .password = word });
    var at: usize = 0;
    while (at + 3 <= data.len) : (at += 3) {
        bytes[mem.read(u16, data[at..][0..2], .little) as usize % bytes.len] = data[at + 2];
    }
    _ = read(a, bytes, .{ .password = word }) catch {};
    const z = Archive.open(a, bytes, .{ .password = word }) catch return;
    for *m in z.items {
        var out = List(u8).init(a);
        z.write_to(m, out.writer()) catch continue;
    }
}

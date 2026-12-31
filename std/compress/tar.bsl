//*
tar 归档（POSIX ustar；放不下的路径照 pax 写一个扩展头，读的时候也认 GNU 的长名字）：读、写。打发布用的包（basalt pack）、
解开下载的包都用它。只管普通文件和目录：读的时候链接、设备、FIFO 这些跳过（包里不该有，下载的包也不展开它们）。
写出来的属主是 0，时间没给（modified = 0）也是 0：同样的文件打出同样的字节。按 Python 的 tarfile 打的包对拍（testdata/sample.tar，tools/compress_fixtures.py 生成）

    const bytes = tar.write(a, &.{ .{ .path = "pkg/a.bsl", .data = text } });
    for e in try tar.read(a, bytes) { … e.path、e.kind、e.data … }

读出来的 data 指着传进来的字节（不拷），path 从 a 分配。大的不用整份在内存里，一项一项地写、读：

    var t = tar.Writer.init(a, out.writer());                 // 外面可以再包 zstd.Compressor、compress.Compressor
    defer t.deinit();
    try t.begin(.{ .path = "big.bin" }, size);                 // 接着正好写 size 个字节，当 io.Writer 用
    try io.copy(t.writer(), file.reader(fs, &buf));
    try t.finish();

    var t = tar.Reader.init(a, in.reader());
    defer t.deinit();
    while (try t.next()) |e| { … e.path、e.kind、e.size，内容从 t.reader() 读，没读完的 next 跳过 … }

会返回的错误：error.truncated（数据没完就没了）、error.bad_archive（头的校验和、数字的写法不对），Writer 写多了、写少了 error.wrong_size
*//

import std.core.fmt;
import std.core.mem;
import std.core.collections.{List, RawList};
import std.io;

pub const Kind = enum { file, dir };

pub const Entry = struct {
    path: []const u8, // 相对路径，/ 分隔（目录不带末尾的 /）
    kind: Kind = .file,
    data: []const u8 = "",
    executable: bool = false, // 有人能执行（mode 里任何一个 x 位；只看文件）
    modified: i64 = 0, // 改的时候，Unix 秒；0 是没记（DateTime.from_unix 换成日期）
};

const block: usize = 512;

// ---------------------------------------------------------------- 写

/// 整份写在内存里
pub fn write(a: mem.Allocator, entries: []const Entry) []u8 {
    var out: RawList(u8) = .{};
    var w = io.ListWriter{ .list = &out, .a };
    var t = Writer.init(a, w.writer());
    defer t.deinit();
    for e in entries { t.add(e) catch unreachable; } // 写进 List 不会失败
    t.finish() catch unreachable;
    return out.to_owned_slice(a);
}

/// 一项一项地写，内容不用整个在内存里
pub const Writer = struct {
    a: mem.Allocator,
    dst: io.Writer,
    head: List(u8), // 正在拼的头
    left: u64 = 0, // 这一项还差几个字节的内容
    pad: usize = 0, // 内容写完要补几个 0

    pub fn init(a: mem.Allocator, dst: io.Writer) Writer {
        return .{ .a, .dst, .head = .init(a) };
    }

    @arena // 只放内存
    pub fn deinit(self: *Writer) void {
        self.head.deinit();
    }

    /// 一项，内容就是 e.data
    pub fn add(self: *Writer, e: Entry) !void {
        try self.begin(e, if (e.kind == .dir) 0 else e.data.len as u64);
        if (e.kind == .file) try self.write(e.data);
    }

    /// 开始一项（e.data 不看），接着正好写 size 个字节。上一项没写够是 error.wrong_size
    pub fn begin(self: *Writer, e: Entry, size: u64) !void {
        try self.close();
        const name = if (e.kind == .dir and !e.path.ends_with("/")) fmt.alloc_print(self.a, $"{e.path}/")
            else mem.dupe(self.a, u8, e.path);
        defer mem.free(self.a, name);
        self.head.clear();
        const long = split_name(name) == null;
        if (long or size >= 1 << 33) { // 前缀 155 + 名字 100 也放不下、11 位八进制写不下的大小：先写一个 pax 头
            var rec = List(u8).init(self.a);
            defer rec.deinit();
            if (long) pax_record(&rec, "path", name);
            var num: [20]u8 = undefined;
            if (size >= 1 << 33) pax_record(&rec, "size", try fmt.buf_print(&num, $"{size}"));
            header(&self.head, "././@PaxHeader", rec.len(), 'x', 0o644, 0);
            self.head.append_slice(rec.items);
            while (self.head.len() % block != 0) self.head.push(0);
        }
        const mode: u32 = if (e.kind == .dir or e.executable) 0o755 else 0o644;
        const shown = if (size >= 1 << 33) 0 else size;
        header(&self.head, name, shown as usize, if (e.kind == .dir) '5' else '0', mode, e.modified);
        try self.dst.write(self.head.items);
        self.left = size;
        self.pad = padding(size);
    }

    pub fn writer(self: *Writer) io.Writer {
        return self as io.Writer;
    }

    pub fn write(self: *Writer, bytes: []const u8) !void {
        if (bytes.len as u64 > self.left) return error.wrong_size;
        try self.dst.write(bytes);
        self.left -= bytes.len as u64;
    }

    pub fn flush(self: *Writer) !void {
        return self.dst.flush();
    }

    /// 写完了：结尾两个全零的块，再让底下的 flush
    pub fn finish(self: *Writer) !void {
        try self.close();
        try self.dst.write(&zeros);
        try self.dst.write(&zeros);
        try self.dst.flush();
    }

    // 收好上一项
    fn close(self: *Writer) !void {
        if (self.left != 0) return error.wrong_size;
        if (self.pad != 0) try self.dst.write(zeros[0..self.pad]);
        self.pad = 0;
    }
};

const zeros = #zero([block]u8);

// 内容后面补到整块要几个 0
fn padding(size: u64) usize {
    return (block - (size % block) as usize) % block;
}

// ustar 的路径：短的整个放名字里，长的在某个 / 处切成前缀（≤ 155）和名字（≤ 100）；切不开是 null
const Split = struct { prefix: []const u8, name: []const u8 };

fn split_name(path: []const u8) ?Split {
    if (path.len <= 100) return .{ .prefix = "", .name = path };
    var i = #min(path.len - 1, 155);
    while (i > 0) : (i -= 1) {
        if (path[i] == '/' and path.len - i - 1 <= 100 and path.len - i - 1 > 0)
            return .{ .prefix = path[0..i], .name = path[i + 1 ..] };
    }
    return null;
}

fn header(out: *List(u8), path: []const u8, size: usize, kind: u8, mode: u32, modified: i64) void {
    var h = #zero([512]u8);
    const parts = split_name(path) ?? Split{ .prefix = "", .name = path[path.len - #min(path.len, 100) ..] }; // 有 pax 头时这里只是个占位
    mem.copy(h[0..100], parts.name);
    octal(h[100..108], mode);
    octal(h[108..116], 0); // uid
    octal(h[116..124], 0); // gid
    octal(h[124..136], size);
    octal(h[136..148], #max(0, modified) as usize);
    for i in [148..156) { h[i] = ' '; } // 算校验和时这 8 个字节当空格
    h[156] = kind;
    mem.copy(h[257..263], "ustar\x00");
    mem.copy(h[263..265], "00");
    mem.copy(h[345..500], parts.prefix);
    var sum: usize = 0;
    for b in h { sum += b; }
    octal(h[148..155], sum); // 6 位八进制 + NUL，后面那个空格留着
    out.append_slice(&h);
}

// 八进制、前面补 0，最后一个字节是 NUL
fn octal(field: []u8, value: usize) void {
    var v = value;
    var i = field.len - 1;
    field[i] = 0;
    while (i > 0) {
        i -= 1;
        field[i] = '0' + #trunc(u8, v & 7);
        v >>= 3;
    }
}

// pax 的一条：“长度 键=值\n”，长度连它自己的位数也算进去
fn pax_record(out: *List(u8), key: []const u8, value: []const u8) void {
    const body = key.len + value.len + 3; // 空格、=、换行
    var total = body + 1;
    while (digits(total) + body != total) total = digits(total) + body;
    out.print($"{total} {key}={value}\n");
}

fn digits(n: usize) usize {
    var d: usize = 1;
    var x = n;
    while (x >= 10) : (x /= 10) d += 1;
    return d;
}

// ---------------------------------------------------------------- 读

/// 整份在内存里的：data 指着传进来的字节
pub fn read(a: mem.Allocator, data: []const u8) ![]Entry {
    var out = List(Entry).init(a);
    errdefer out.deinit();
    var src = io.BytesReader.init(data);
    var t = Reader.init(a, src.reader());
    defer t.deinit();
    while (try t.next()) |e| {
        const at = src.pos; // 头刚读完，后面就是内容
        if (e.size > (data.len - at) as u64) return error.truncated;
        out.push(.{
            .path = mem.dupe(a, u8, e.path), .kind = e.kind, .data = data[at .. at + e.size as usize],
            .executable = e.executable, .modified = e.modified
        });
    }
    return out.to_owned_slice();
}

/// 读到的一项。path 到下一次 next 以前有效
pub const Item = struct {
    path: []const u8, // 目录不带末尾的 /
    kind: Kind,
    size: u64, // 内容有多少字节（目录是 0）
    executable: bool,
    modified: i64
};

/// 一项一项地读，内容不用整个在内存里
pub const Reader = struct {
    a: mem.Allocator,
    src: io.Reader,
    name: List(u8), // 这一项的路径
    left: u64 = 0, // 这一项还有几个字节的内容没读
    pad: usize = 0,

    pub fn init(a: mem.Allocator, src: io.Reader) Reader {
        return .{ .a, .src, .name = .init(a) };
    }

    @arena // 只放内存
    pub fn deinit(self: *Reader) void {
        self.name.deinit();
    }

    /// 下一项，完了是 null。上一项的内容没读完就跳过
    @until_next_call
    pub fn next(self: *Reader) !?Item {
        var named = false; // pax 的 path / GNU 的 L：给下一项
        var sized: ?u64 = null; // pax 的 size
        while (true) {
            try self.skip();
            var h: [block]u8 = undefined;
            const got = try self.fill(&h);
            if (got == 0 or got == block and all_zero(&h)) return null; // 有的不写结尾那两块
            if (got != block) return error.truncated;
            if (!checksum_ok(&h)) return error.bad_archive;
            const size = sized ?? try number(h[124..136]) as u64;
            self.left = size;
            self.pad = padding(size);
            switch (h[156]) {
                'x', 'L' => {
                    if (size > 1 << 20) return error.bad_archive; // 一条路径写不了这么长
                    const body = mem.alloc(self.a, u8, size as usize);
                    defer mem.free(self.a, body);
                    if (try self.fill(body) != body.len) return error.truncated;
                    self.left = 0;
                    const long = if (h[156] == 'L') mem.cstr_at(body, 0) else try pax(body, "path");
                    if (long) |p| {
                        self.name.clear();
                        self.name.append_slice(p);
                        named = true;
                    }
                    if (h[156] == 'x')
                        if (try pax(body, "size")) |n| sized = fmt.parse_int(u64, n, 10) catch return error.bad_archive;
                    continue;
                },
                'g' => continue, // 整个包的 pax 属性：不用
                '0', 0, '7', '5' => {},
                else => { // 链接、设备、FIFO 这些：跳过
                    named = false;
                    sized = null;
                    continue;
                },
            }
            if (!named) full_name(&self.name, &h);
            while (self.name.len() > 0 and self.name.items[^1] == '/') _ = self.name.pop();
            const mode = try number(h[100..108]);
            const kind: Kind = if (h[156] == '5') .dir else .file;
            if (kind == .dir) try self.skip();
            return .{
                .path = self.name.items, .kind, .size = if (kind == .file) size else 0,
                .executable = kind == .file and mode & 0o111 != 0, .modified = (try number(h[136..148])) as i64
            };
        }
    }

    pub fn reader(self: *Reader) io.Reader {
        return self as io.Reader;
    }

    /// 读这一项的内容，读完了是 0
    pub fn read(self: *Reader, buf: []u8) !usize {
        const most = #min(buf.len as u64, self.left) as usize;
        if (most == 0) return 0;
        const n = try self.src.read(buf[0..most]);
        if (n == 0) return error.truncated;
        self.left -= n as u64;
        return n;
    }

    // 上一项剩下的内容和补的 0
    fn skip(self: *Reader) !void {
        var rest = self.left + self.pad as u64;
        self.left = 0;
        self.pad = 0;
        var tmp: [4096]u8 = undefined;
        while (rest != 0) {
            const n = try self.src.read(tmp[0 .. #min(rest, tmp.len as u64) as usize]);
            if (n == 0) return error.truncated;
            rest -= n as u64;
        }
    }

    // 读满 out，给读了几个（到头了会少）
    fn fill(self: *Reader, out: []u8) !usize {
        var n: usize = 0;
        while (n < out.len) {
            const k = try self.src.read(out[n..]);
            if (k == 0) break;
            n += k;
        }
        return n;
    }
};

fn all_zero(b: []const u8) bool {
    for x in b {
        if (x != 0) return false;
    }
    return true;
}

// 校验和：头的字节加起来（校验和那 8 个当空格）；老的实现按有符号的字节算，两种都认
fn checksum_ok(h: []const u8) bool {
    const want = number(h[148..156]) catch return false;
    var unsigned: usize = 0;
    var signed: isize = 0;
    for b, i in h, [0..) {
        const x: u8 = if (i >= 148 and i < 156) ' ' else b;
        unsigned += x;
        signed += #bit_cast(i8, x);
    }
    return unsigned == want or signed == want as isize;
}

// 数字字段：八进制的文字（前后可以有空格、NUL）；最高位是 1 的是大端的二进制（GNU 给超过 8 GiB 的大小用）
fn number(f: []const u8) !usize {
    if (f.len > 0 and f[0] & 0x80 != 0) {
        var v: u64 = f[0] & 0x7f;
        for b in f[1..] { v = (v << 8) | b; }
        return v as usize;
    }
    var v: usize = 0;
    var seen = false;
    for b in f {
        if (b == 0 or b == ' ') {
            if (seen) break;
            continue;
        }
        if (b < '0' or b > '7') return error.bad_archive;
        v = v * 8 + (b - '0');
        seen = true;
    }
    return v;
}

// ustar 的前缀 + 名字
fn full_name(out: *List(u8), h: []const u8) void {
    out.clear();
    if (h[257..262] == "ustar") {
        const prefix = mem.cstr_at(h[345..500], 0);
        if (prefix.len != 0) out.print($"{prefix}/");
    }
    out.append_slice(mem.cstr_at(h[0..100], 0));
}

// pax 扩展头里叫 key 的那条（没有是 null）
fn pax(body: []const u8, key: []const u8) !?[]const u8 {
    var at: usize = 0;
    var found: ?[]const u8 = null;
    while (at < body.len) {
        const sp = (body[at..].index_of(" ") ?? return error.bad_archive) + at;
        var len: usize = 0;
        for c in body[at..sp] {
            if (c < '0' or c > '9') return error.bad_archive;
            len = len * 10 + (c - '0');
        }
        if (len == 0 or at + len > body.len or body[at + len - 1] != '\n') return error.bad_archive;
        const rec = body[sp + 1 .. at + len - 1];
        const eq = rec.index_of("=") ?? return error.bad_archive;
        if (rec[0..eq] == key) found = rec[eq + 1 ..];
        at += len;
    }
    return found;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

fn repeat(a: mem.Allocator, s: []const u8, n: usize) []const u8 {
    var out = List(u8).init(a);
    for _ in [0..n) { out.append_slice(s); }
    return out.to_owned_slice();
}

test "tar：写出来再读回来一样（短路径、要切前缀的、只能走 pax 的、目录、空文件、可执行位）" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const deep = fmt.alloc_print(a, $"pkg/{repeat(a, "d123456789/", 12)}x.bsl"); // 136 个字节：前缀 + 名字
    const huge = fmt.alloc_print(a, $"pkg/{repeat(a, "y", 260)}/z.txt"); // 270 个字节：pax
    const entries = [_]Entry{
        .{ .path = "pkg", .kind = .dir },
        .{ .path = "pkg/a.bsl", .data = "pub fn f() void {}\n" },
        .{ .path = "pkg/run.sh", .data = "#!/bin/sh\n", .executable = true },
        .{ .path = deep, .data = "deep" },
        .{ .path = huge, .data = "中文" },
        .{ .path = "pkg/empty" },
    };
    const bytes = write(a, &entries);
    try #expect(bytes.len % block == 0);
    const back = try read(a, bytes);
    try #expect(back.len == entries.len);
    for e, i in entries, [0..) {
        try #expect(back[i].path == e.path);
        try #expect(back[i].kind == e.kind and back[i].data == e.data and back[i].executable == e.executable);
    }
    // 同样的输入打出同样的字节
    try #expect(write(a, &entries) == bytes);
}

test "tar：读 Python 的 tarfile 打的包（pax 格式：长路径、目录、可执行位；软链接跳过）" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const es = try read(a, #embed_file("testdata/sample.tar"));
    try #expect(es.len == 6); // 软链接那项跳过了
    try #expect(es[0].path == "pkg" and es[0].kind == .dir);
    try #expect(es[1].path == "pkg/package.jsonc" and es[1].data == "{ \"name\": \"pkg\" }\n" and !es[1].executable);
    try #expect(es[2].path == "pkg/run.sh" and es[2].executable);
    try #expect(es[3].path == "pkg/dir00/dir01/dir02/dir03/dir04/dir05/dir06/dir07/dir08/dir09/dir10/dir11/deep.bsl"
        and es[3].data == "pub const x = 1;\n");
    try #expect(es[4].path.ends_with("/leaf.txt") and es[4].path.len > 230 and es[4].data == "中文内容");
    try #expect(es[5].path == "pkg/empty.txt" and es[5].data.len == 0);
}

test "tar：截断的、校验和不对的报错" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = write(a, &.{.{ .path = "f", .data = repeat(a, "x", 600) }});
    try #expect_error(error.truncated, read(a, bytes[0..700]));
    var bad = mem.dupe(a, u8, bytes);
    bad[0] = 'g'; // 名字改了、校验和没跟上
    try #expect_error(error.bad_archive, read(a, bad));
}

test "tar：一项一项地写和读：内容分几次写、只读一半的会跳过、长路径、超过 8 GiB 的大小走 pax、写多写少都报" {
    const a = testing.allocator();
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    var w = io.ListWriter{ .list = &out, .a };
    var t = Writer.init(a, w.writer());
    defer t.deinit();
    const long = "很长的文件夹名/".repeat(a, 30);
    defer mem.free(a, long);
    try t.add(.{ .path = long, .kind = .dir });
    try t.begin(.{ .path = "big.bin", .executable = true, .modified = 1_700_000_000 }, 10_000);
    for i in [0 as usize .. 10) { try t.write(&#splat([1000]u8, i as u8)); }
    try #expect_error(error.wrong_size, t.write("x"));
    try t.add(.{ .path = "end.txt", .data = "bye" });
    try t.finish();
    try #expect(out.items.len % block == 0);
    var src = io.BytesReader.init(out.items);
    var r = Reader.init(a, src.reader());
    defer r.deinit();
    const dir = (try r.next()).!;
    try #expect(dir.kind == .dir and dir.path == long[0..^1] and dir.size == 0);
    const big = (try r.next()).!;
    try #expect(big.path == "big.bin" and big.size == 10_000 and big.executable and big.modified == 1_700_000_000);
    var half: [4000]u8 = undefined;
    try #expect(try r.read(&half) == 4000 and half[3999] == 3);
    const end = (try r.next()).!;
    try #expect(end.path == "end.txt" and !end.executable);
    try #expect(try r.read(&half) == 3 and half[0..3] == "bye" and try r.read(&half) == 0);
    try #expect(try r.next() == null);

    // 9 GiB 的一项：只写头，看读出来的大小
    out.clear();
    var huge = Writer.init(a, w.writer());
    defer huge.deinit();
    try huge.begin(.{ .path = "disk.img" }, 9 << 30);
    try #expect_error(error.wrong_size, huge.finish());
    src = io.BytesReader.init(out.items);
    var back = Reader.init(a, src.reader());
    defer back.deinit();
    try #expect((try back.next()).!.size == 9 << 30);
    try #expect_error(error.truncated, back.next());
}

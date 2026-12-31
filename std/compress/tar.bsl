//! tar 归档（POSIX ustar；放不下的路径照 pax 写一个扩展头，读的时候也认 GNU 的长名字）：读、写。打发布用的包（basalt pack）、
//! 解开下载的包都用它。只管普通文件和目录：读的时候链接、设备、FIFO 这些跳过（包里不该有，下载的包也不展开它们）。
//! 写出来的属主是 0，时间没给（modified = 0）也是 0：同样的文件打出同样的字节。按 Python 的 tarfile 打的包对拍（testdata/sample.tar，tools/compress_fixtures.py 生成）
//!
//!     const bytes = tar.write(a, &.{ .{ .path = "pkg/a.bsl", .data = text } });
//!     for e in try tar.read(a, bytes) { … e.path、e.kind、e.data … }
//!
//! 读出来的 data 指着传进来的字节（不拷），path 从 a 分配。
//! 会返回的错误：error.truncated（数据没完就没了）、error.bad_archive（头的校验和、数字的写法不对）

import std.core.mem;
import std.core.collections.{List};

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

pub fn write(a: mem.Allocator, entries: []const Entry) []u8 {
    var out = List(u8).init(a);
    for e in entries {
        const name = if (e.kind == .dir) join(a, e.path, "/") else e.path;
        if (split_name(name) == null) { // 前缀 155 + 名字 100 也放不下：先写一个 pax 头带完整的路径
            const rec = pax_record(a, "path", name);
            header(&out, "././@PaxHeader", rec.len, 'x', 0o644, 0);
            out.append_slice(rec);
            pad(&out);
        }
        const mode: u32 = if (e.kind == .dir or e.executable) 0o755 else 0o644;
        header(&out, name, if (e.kind == .dir) 0 else e.data.len, if (e.kind == .dir) '5' else '0', mode, e.modified);
        if (e.kind == .file) {
            out.append_slice(e.data);
            pad(&out);
        }
    }
    for _ in [0 .. 2 * block) { out.push(0); } // 结尾：两个全零的块
    return out.to_owned_slice();
}

fn join(a: mem.Allocator, x: []const u8, y: []const u8) []const u8 {
    if (x.ends_with(y)) return x;
    const s = mem.alloc(a, u8, x.len + y.len);
    mem.copy(s, x);
    mem.copy(s[x.len..], y);
    return s;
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

fn pad(out: *List(u8)) void {
    while (out.len() % block != 0) out.push(0);
}

// pax 的一条：“长度 键=值\n”，长度连它自己的位数也算进去
fn pax_record(a: mem.Allocator, key: []const u8, value: []const u8) []const u8 {
    const body = key.len + value.len + 3; // 空格、=、换行
    var total = body + 1;
    while (digits(total) + body != total) total = digits(total) + body;
    var out = List(u8).init(a);
    var num: [20]u8 = undefined;
    var k = num.len;
    var t = total;
    while (true) {
        k -= 1;
        num[k] = '0' + #trunc(u8, t % 10);
        t /= 10;
        if (t == 0) break;
    }
    out.append_slice(num[k..]);
    out.push(' ');
    out.append_slice(key);
    out.push('=');
    out.append_slice(value);
    out.push('\n');
    return out.to_owned_slice();
}

fn digits(n: usize) usize {
    var d: usize = 1;
    var x = n;
    while (x >= 10) : (x /= 10) d += 1;
    return d;
}

// ---------------------------------------------------------------- 读

pub fn read(a: mem.Allocator, data: []const u8) ![]Entry {
    var out = List(Entry).init(a);
    errdefer out.deinit();
    var pos: usize = 0;
    var long_name: ?[]const u8 = null; // pax 的 path / GNU 的 L：给下一项
    while (pos + block <= data.len) {
        const h = data[pos .. pos + block];
        if (all_zero(h)) break;
        if (!checksum_ok(h)) return error.bad_archive;
        const size = try number(h[124..136]);
        const body_at = pos + block;
        if (size > data.len - body_at) return error.truncated;
        const body = data[body_at .. body_at + size];
        pos = body_at + mem.align_forward(size, block);
        switch (h[156]) {
            'x' => {
                if (try pax_path(body)) |p| long_name = p;
                continue;
            },
            'g' => continue, // 整个包的 pax 属性：不用
            'L' => {
                long_name = mem.cstr_at(body, 0);
                continue;
            },
            '0', 0, '7', '5' => {},
            else => { // 链接、设备、FIFO 这些：跳过
                long_name = null;
                continue;
            },
        }
        var path = long_name ?? full_name(a, h);
        long_name = null;
        while (path.len > 0 and path[^1] == '/') path = path[0..^1];
        const mode = try number(h[100..108]);
        const kind: Kind = if (h[156] == '5') .dir else .file;
        out.push(.{
            .path = mem.dupe(a, u8, path),
            .kind,
            .data = if (kind == .file) body else "",
            .executable = kind == .file and mode & 0o111 != 0,
            .modified = (try number(h[136..148])) as i64
        });
    }
    return out.to_owned_slice();
}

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
fn full_name(a: mem.Allocator, h: []const u8) []const u8 {
    const name = mem.cstr_at(h[0..100], 0);
    if (h[257..262] != "ustar") return name;
    const prefix = mem.cstr_at(h[345..500], 0);
    if (prefix.len == 0) return name;
    const s = mem.alloc(a, u8, prefix.len + 1 + name.len);
    mem.copy(s, prefix);
    s[prefix.len] = '/';
    mem.copy(s[prefix.len + 1 ..], name);
    return s;
}

// pax 扩展头里的 path（没有是 null）
fn pax_path(body: []const u8) !?[]const u8 {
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
        if (rec[0..eq] == "path") found = rec[eq + 1 ..];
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
    const deep = join(a, join(a, "pkg/", repeat(a, "d123456789/", 12)), "x.bsl"); // 136 个字节：前缀 + 名字
    const huge = join(a, join(a, "pkg/", repeat(a, "y", 260)), "/z.txt"); // 270 个字节：pax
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

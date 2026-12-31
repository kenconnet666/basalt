//*
静态文件用的（Request.respond_file、respond_dir）：按扩展名定类型；网址里的路径落到一个文件夹底下，跑不出去；Range 要哪一段。
*//

import std.core.fmt;
import std.core.mem;
import std.core.collections.{List};
import std.core.testing;
import std.core.text.ascii;
import std.io.path;

const types = [_].{ []const u8, []const u8 }{
    .{ "html", "text/html; charset=utf-8" }, .{ "htm", "text/html; charset=utf-8" },
    .{ "css", "text/css; charset=utf-8" }, .{ "js", "text/javascript; charset=utf-8" },
    .{ "mjs", "text/javascript; charset=utf-8" }, .{ "json", "application/json" }, .{ "map", "application/json" },
    .{ "txt", "text/plain; charset=utf-8" }, .{ "md", "text/markdown; charset=utf-8" },
    .{ "csv", "text/csv; charset=utf-8" }, .{ "xml", "application/xml" }, .{ "svg", "image/svg+xml" },
    .{ "png", "image/png" }, .{ "jpg", "image/jpeg" }, .{ "jpeg", "image/jpeg" }, .{ "gif", "image/gif" },
    .{ "webp", "image/webp" }, .{ "avif", "image/avif" }, .{ "ico", "image/x-icon" }, .{ "bmp", "image/bmp" },
    .{ "woff", "font/woff" }, .{ "woff2", "font/woff2" }, .{ "ttf", "font/ttf" }, .{ "otf", "font/otf" },
    .{ "mp4", "video/mp4" }, .{ "webm", "video/webm" }, .{ "mov", "video/quicktime" }, .{ "mp3", "audio/mpeg" },
    .{ "wav", "audio/wav" }, .{ "ogg", "audio/ogg" }, .{ "flac", "audio/flac" }, .{ "m4a", "audio/mp4" },
    .{ "wasm", "application/wasm" }, .{ "pdf", "application/pdf" }, .{ "zip", "application/zip" },
    .{ "gz", "application/gzip" }, .{ "tar", "application/x-tar" }, .{ "webmanifest", "application/manifest+json" },
    .{ "doc", "application/msword" },
    .{ "docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document" },
    .{ "xls", "application/vnd.ms-excel" },
    .{ "xlsx", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet" },
    .{ "ppt", "application/vnd.ms-powerpoint" },
    .{ "pptx", "application/vnd.openxmlformats-officedocument.presentationml.presentation" },
    .{ "epub", "application/epub+zip" }, .{ "rtf", "application/rtf" }, .{ "7z", "application/x-7z-compressed" },
    .{ "ics", "text/calendar; charset=utf-8" }, .{ "vcf", "text/vcard; charset=utf-8" }, .{ "eml", "message/rfc822" }
};

/// 文件名（路径也行）对应的 Content-Type；不认得的是 application/octet-stream（浏览器当下载）
@also_called("content_type", "guess_type", "type_by_extension", "from_extension", "media_type")
pub fn mime_type(file: []const u8) []const u8 {
    const ext = path.extension(file);
    if (ext.len > 1) for t in types { if (ascii.eql_ignore_case(t.0, ext[1..])) return t.1; }
    return "application/octet-stream";
}

/// 网址里的路径（/a%20b/c.png）落在 dir 底下的哪个文件；想跑出去的（..、反斜杠、盘符、%00）是 null。从 a 分配
pub fn under(@arena a: mem.Allocator, dir: []const u8, url: []const u8) ?[]const u8 {
    var out = List(u8).init(a);
    out.append_slice(dir);
    var it = url.split("/");
    while (it.next()) |raw| {
        const part = percent_decode(a, raw);
        if (part.len == 0 or part == ".") continue;
        if (part == "..") return null;
        for c in part { if (c in "/\\:\0") return null; }
        out.push('/');
        out.append_slice(part);
    }
    return out.items;
}

// %xx 解开；% 后面不是两个十六进制数的照原样
fn percent_decode(@arena a: mem.Allocator, s: []const u8) []const u8 {
    if (s.index_of_byte('%') == null) return s;
    var out = List(u8).init(a);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len and ascii.is_hex(s[i + 1]) and ascii.is_hex(s[i + 2])) {
            out.push(fmt.parse_int(u8, s[i + 1 .. i + 3], 16) catch s[i]);
            i += 2;
        } else out.push(s[i]);
    }
    return out.items;
}

pub const Range = struct { from: u64, to: u64 }; // [from, to)

pub const Asked = union(enum) { all, part: Range, outside }; // outside：要的不在文件里，回 416

/// Range: bytes=0-499、bytes=500-、bytes=-500（末尾的）。没有、写得不认得、一次要几段的都当要全部
pub fn asked_range(header: ?[]const u8, size: u64) Asked {
    const h = header ?? return .all;
    const spec = h.strip_prefix("bytes=") ?? return .all;
    const dash = spec.index_of_byte('-') ?? return .all;
    const a = spec[0..dash].trim();
    const b = spec[dash + 1 ..].trim();
    if (a.len == 0) { // 末尾的 b 个
        const n = fmt.parse_int(u64, b, 10) catch return .all;
        if (n == 0) return .outside;
        return .{ .part = .{ .from = size -| n, .to = size } };
    }
    const from = fmt.parse_int(u64, a, 10) catch return .all;
    if (from >= size) return .outside;
    const last = if (b.len == 0) size - 1 else fmt.parse_int(u64, b, 10) catch return .all;
    if (last < from) return .all;
    return .{ .part = .{ .from, .to = #min(last, size - 1) + 1 } };
}

test "文件的类型、网址落到哪个文件、要哪一段" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    try #expect(mime_type("a/b.PNG") == "image/png" and mime_type("x.tar.gz") == "application/gzip");
    try #expect(mime_type("Makefile") == "application/octet-stream"
        and mime_type(".html") == "application/octet-stream");
    try #expect(under(a, "public", "/a%20b//./c.png").! == "public/a b/c.png"
        and under(a, "public", "/").! == "public");
    for bad in [_][]const u8{ "/../x", "/a/%2e%2e/b", "/a%2f..%2fb", "/c:/x", "/a%5Cb", "/a%00" } {
        try #expect(under(a, "public", bad) == null);
    }
    try #expect(under(a, "public", "/100%").! == "public/100%");
    try #expect(asked_range(null, 10) == .all and asked_range("bytes=1-2,4-5", 10) == .all);
    try #expect(asked_range("bytes=2-4", 10) is .part p and p.from == 2 and p.to == 5);
    try #expect(asked_range("bytes=7-", 10) is .part q and q.from == 7 and q.to == 10);
    try #expect(asked_range("bytes=-3", 10) is .part r and r.from == 7 and r.to == 10);
    try #expect(asked_range("bytes=10-", 10) == .outside);
}

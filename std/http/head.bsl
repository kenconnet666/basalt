//*
HTTP/1.1 的头（RFC 9110 / 9112）：请求行、状态行、头字段的解析和写出，从头算出正文怎么分帧、连接留不留。
解析不分配：头字段的名字和值都是指在调用方缓冲里的切片。行尾认 CRLF，也认单独的 LF（RFC 9112 第 2.2 节）；
头字段折行（obs-fold）、名字后面带空白、值里有 CR / NUL、请求里 Transfer-Encoding 和 Content-Length 都有、
几个 Content-Length 不一样——这些都当坏的请求（走私攻击靠的就是两边分帧不一致）。
*//

import std.io;
import std.core.mem;
import std.core.text;

pub const Method = enum { get, head, post, put, delete, connect, options, trace, patch, other };

pub const Version = enum { http10, http11 };

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

// 正文的压缩（Content-Encoding）
pub const Encoding = enum { identity, gzip, deflate, zstd, other };

// 出错的原因（Server 回给对面的状态码按它挑）
pub const Error = error{
    bad_request_line, // 请求行 / 状态行写错了
    bad_version, // 不是 HTTP/1.0 / 1.1
    bad_header, // 头字段写错了
    too_many_headers,
    head_too_large, // 头比缓冲大
    bad_content_length,
    bad_transfer_encoding,
    bad_chunk, // 分块的长度、结尾写错了
    truncated, // 头或者正文没完连接就断了
    body_too_large, // read_all 的上限
    bad_encoding, // gzip / deflate / zstd 的正文解不开
    bad_url,
    unsupported_scheme, // 不是 http / https
    websocket_handshake, // 对面不肯升级成 WebSocket、Sec-WebSocket-Accept 不对
    tls_failed, // HTTPS 的握手失败（证书不对、对面不说 TLS 1.3……，细节在 FetchOptions.tls_diagnostics）
    too_many_redirects,
    connect_failed,
    read_failed,
    write_failed,
    out_of_memory,
};

pub const max_headers: usize = 100;

// 解析出来的请求头 / 响应头
pub const Head = struct {
    method: Method = .get,
    method_text: []const u8 = "", // 原样的方法名（other 时看它）
    target: []const u8 = "", // 请求的目标（/path?query）
    status: u16 = 0,
    reason: []const u8 = "",
    version: Version = .http11,
    headers: [max_headers]Header = undefined,
    nheaders: usize = 0,
    // 从头字段算出来的
    content_length: ?u64 = null,
    chunked: bool = false,
    keep_alive: bool = true,
    expect_continue: bool = false,
    encoding: Encoding = .identity,

    // 第一个叫 name 的头字段的值（名字不分大小写）
    pub fn get(self: *const Head, name: []const u8) ?[]const u8 {
        for (self.headers[0..self.nheaders]) |h| {
            if (text.ascii.eql_ignore_case(h.name, name)) return h.value;
        }
        return null;
    }

    // 叫 name 的头字段（逗号分开的一串，Connection: keep-alive, Upgrade）里有 token（都不分大小写）
    pub fn has_token(self: *const Head, name: []const u8, token: []const u8) bool {
        var it = self.get(name) orelse return false;
        while (it.len > 0) {
            const comma = it.index_of_byte(',');
            const one = (if (comma) |c| it[0..c] else it).trim_chars(" \t");
            if (text.ascii.eql_ignore_case(one, token)) return true;
            it = if (comma) |c| it[c + 1 ..] else "";
        }
        return false;
    }

    pub fn all(self: *const Head) []const Header {
        return self.headers[0..self.nheaders];
    }
};

fn is_tchar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or "!#$%&'*+-.^_`|~".index_of_byte(c) != null;
}

fn is_token(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!is_tchar(c)) return false;
    }
    return true;
}

// 下一行（不含行尾；CRLF 和单独的 LF 都算行尾）；pos 前进到下一行开头
fn next_line(s: []const u8, pos: *usize) Error![]const u8 {
    const start = pos.*;
    const nl = s[start..].index_of_byte('\n') orelse return error.bad_header;
    var end = start + nl;
    pos.* = end + 1;
    if (end > start and s[end - 1] == '\r') end -= 1;
    return s[start..end];
}

fn parse_version(s: []const u8) Error!Version {
    if (s == "HTTP/1.1") return .http11;
    if (s == "HTTP/1.0") return .http10;
    if (s.len == 8 and s.starts_with("HTTP/") and s[6] == '.') return error.bad_version;
    return error.bad_request_line;
}

fn method_of(s: []const u8) Method {
    const names = [_][]const u8{ "GET", "HEAD", "POST", "PUT", "DELETE", "CONNECT", "OPTIONS", "TRACE", "PATCH" };
    const methods = [_]Method{ .get, .head, .post, .put, .delete, .connect, .options, .trace, .patch };
    for (names, 0..) |n, i| {
        if (s == n) return methods[i];
    }
    return .other;
}

// 方法写出来的样子（other 没有固定的写法：用 Head.method_text）
pub fn method_name(m: Method) []const u8 {
    return switch (m) {
        .get => "GET", .head => "HEAD", .post => "POST", .put => "PUT", .delete => "DELETE",
        .connect => "CONNECT", .options => "OPTIONS", .trace => "TRACE", .patch => "PATCH", .other => "",
    };
}

// text 是请求头（到空行为止，含空行）
pub fn parse_request(text_in: []const u8, head: *Head) Error!void {
    head.* = .{};
    var pos: usize = 0;
    // 请求行前面的空行忽略（RFC 9112 第 2.2 节）
    var line = next_line(text_in, &pos) catch |err| return err;
    while (line.len == 0) line = next_line(text_in, &pos) catch |err| return err;
    const sp1 = line.index_of_byte(' ') orelse return error.bad_request_line;
    const rest = line[sp1 + 1 ..];
    const sp2 = rest.index_of_byte(' ') orelse return error.bad_request_line;
    head.method_text = line[0..sp1];
    head.target = rest[0..sp2];
    if (!is_token(head.method_text) or head.target.len == 0) return error.bad_request_line;
    for (head.target) |c| {
        if (c <= ' ' or c == 0x7f) return error.bad_request_line;
    }
    head.method = method_of(head.method_text);
    head.version = parse_version(rest[sp2 + 1 ..]) catch |err| return err;
    parse_fields(text_in, &pos, head, true) catch |err| return err;
}

// text 是响应头（到空行为止，含空行）
pub fn parse_response(text_in: []const u8, head: *Head) Error!void {
    head.* = .{};
    var pos: usize = 0;
    const line = next_line(text_in, &pos) catch |err| return err;
    if (line.len < 12 or line[8] != ' ') return error.bad_request_line;
    head.version = parse_version(line[0..8]) catch |err| return err;
    var status: u16 = 0;
    for (line[9..12]) |c| {
        if (c < '0' or c > '9') return error.bad_request_line;
        status = status * 10 + (c - '0');
    }
    if (status < 100 or (line.len > 12 and line[12] != ' ')) return error.bad_request_line;
    head.status = status;
    head.reason = if (line.len > 13) line[13..] else "";
    parse_fields(text_in, &pos, head, false) catch |err| return err;
}

fn parse_fields(s: []const u8, pos: *usize, head: *Head, is_request: bool) Error!void {
    var te_seen = false;
    var connection_close = false;
    var connection_keep = false;
    while (true) {
        const line = next_line(s, pos) catch |err| return err;
        if (line.len == 0) break;
        if (line[0] == ' ' or line[0] == '\t') return error.bad_header; // 折行
        const colon = line.index_of_byte(':') orelse return error.bad_header;
        const name = line[0..colon];
        if (!is_token(name)) return error.bad_header; // 名字后面不能有空白
        const value = line[colon + 1 ..].trim_chars(" \t");
        for (value) |c| {
            if (c == '\r' or c == 0 or c == '\n') return error.bad_header;
        }
        if (head.nheaders == max_headers) return error.too_many_headers;
        head.headers[head.nheaders] = .{ .name, .value };
        head.nheaders += 1;
        if (text.ascii.eql_ignore_case(name, "content-length")) {
            // 可以是逗号分开的几个一样的值，几个头也要一样
            var it = value;
            while (true) {
                const comma = it.index_of_byte(',');
                const one = (if (comma) |c| it[0..c] else it).trim_chars(" \t");
                const n = parse_length(one) orelse return error.bad_content_length;
                if (head.content_length) |old| {
                    if (old != n) return error.bad_content_length;
                }
                head.content_length = n;
                if (comma) |c| it = it[c + 1 ..] else break;
            }
        } else if (text.ascii.eql_ignore_case(name, "transfer-encoding")) {
            te_seen = true;
            // 最后一个编码是 chunked 才按分块读
            const last = (if (last_comma(value)) |c| value[c + 1 ..] else value).trim_chars(" \t");
            head.chunked = text.ascii.eql_ignore_case(last, "chunked");
        } else if (text.ascii.eql_ignore_case(name, "connection")) {
            var it = value;
            while (it.len > 0) {
                const comma = it.index_of_byte(',');
                const one = (if (comma) |c| it[0..c] else it).trim_chars(" \t");
                if (text.ascii.eql_ignore_case(one, "close")) connection_close = true;
                if (text.ascii.eql_ignore_case(one, "keep-alive")) connection_keep = true;
                it = if (comma) |c| it[c + 1 ..] else "";
            }
        } else if (text.ascii.eql_ignore_case(name, "expect")) {
            head.expect_continue = text.ascii.eql_ignore_case(value, "100-continue");
        } else if (text.ascii.eql_ignore_case(name, "content-encoding")) {
            head.encoding = if (text.ascii.eql_ignore_case(value, "gzip") or text.ascii.eql_ignore_case(value, "x-gzip")) .gzip
                else if (text.ascii.eql_ignore_case(value, "deflate")) .deflate
                else if (text.ascii.eql_ignore_case(value, "zstd")) .zstd
                else if (text.ascii.eql_ignore_case(value, "identity")) .identity
                else .other;
        }
    }
    if (te_seen) {
        if (is_request and (!head.chunked or head.content_length != null)) return error.bad_transfer_encoding;
        head.content_length = null; // 响应里两个都有时按 Transfer-Encoding
    }
    head.keep_alive = if (head.version == .http11) !connection_close else connection_keep and !connection_close;
}

fn last_comma(s: []const u8) ?usize {
    var i = s.len;
    while (i > 0) {
        i -= 1;
        if (s[i] == ',') return i;
    }
    return null;
}

// 十进制的长度（只有数字，不超过 u64）
fn parse_length(s: []const u8) ?u64 {
    if (s.len == 0 or s.len > 19) return null;
    var n: u64 = 0;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
        n = n * 10 + (c - '0');
    }
    return n;
}

// 常见状态码的原因短语
pub fn reason(status: u16) []const u8 {
    return switch (status) {
        100 => "Continue", 101 => "Switching Protocols",
        200 => "OK", 201 => "Created", 202 => "Accepted", 204 => "No Content", 206 => "Partial Content",
        301 => "Moved Permanently", 302 => "Found", 303 => "See Other", 304 => "Not Modified", 307 => "Temporary Redirect", 308 => "Permanent Redirect",
        400 => "Bad Request", 401 => "Unauthorized", 403 => "Forbidden", 404 => "Not Found", 405 => "Method Not Allowed",
        408 => "Request Timeout", 411 => "Length Required", 413 => "Content Too Large", 414 => "URI Too Long",
        417 => "Expectation Failed", 426 => "Upgrade Required", 429 => "Too Many Requests", 431 => "Request Header Fields Too Large",
        500 => "Internal Server Error", 501 => "Not Implemented", 502 => "Bad Gateway", 503 => "Service Unavailable",
        504 => "Gateway Timeout", 505 => "HTTP Version Not Supported",
        else => "",
    };
}

// 这个状态码的响应不带正文（1xx、204、304）
pub fn status_has_body(status: u16) bool {
    return status >= 200 and status != 204 and status != 304;
}

// 头字段写出去之前查一下：名字是 token、值里没有 CR / LF / NUL（不然对面会当成另一个头，是注入）
pub fn check_header(h: Header) Error!void {
    if (!is_token(h.name)) return error.bad_header;
    for (h.value) |c| {
        if (c == '\r' or c == '\n' or c == 0) return error.bad_header;
    }
}

// Date 头的写法（IMF-fixdate，RFC 9110 第 5.6.7 节）："Sun, 06 Nov 1994 08:49:37 GMT"
pub fn http_date(buf: *[29]u8, unix_seconds: u64) []const u8 {
    const days = unix_seconds / 86400;
    const secs = unix_seconds - days * 86400;
    // 1970-01-01 是星期四；公历的年月日照 Howard Hinnant 的 civil_from_days
    const wd = ((days % 7) + 11) % 7; // 0 是星期日
    const z = days + 719468;
    const era = z / 146097;
    const doe = z - era * 146097;
    const yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp = (5 * doy + 2) / 153;
    const d = doy - (153 * mp + 2) / 5 + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + (if (m <= 2) 1 else 0);
    const wdays = "SunMonTueWedThuFriSat";
    const months = "JanFebMarAprMayJunJulAugSepOctNovDec";
    const w = (wd * 3) as usize;
    const mo = ((m - 1) * 3) as usize;
    const out = buf[0..];
    mem.copy(out[0..3], wdays[w .. w + 3]);
    out[3] = ',';
    out[4] = ' ';
    two(out[5..7], d);
    out[7] = ' ';
    mem.copy(out[8..11], months[mo .. mo + 3]);
    out[11] = ' ';
    two(out[12..14], y / 100);
    two(out[14..16], y % 100);
    out[16] = ' ';
    two(out[17..19], secs / 3600);
    out[19] = ':';
    two(out[20..22], secs / 60 % 60);
    out[22] = ':';
    two(out[23..25], secs % 60);
    mem.copy(out[25..29], " GMT");
    return out;
}

fn two(dst: []u8, v: u64) void {
    dst[0] = '0' + (v / 10) as u8;
    dst[1] = '0' + (v % 10) as u8;
}

// 写一个请求头（headers 里写了 Host 就不再补）
pub fn write_request_head(w: io.Writer, method: []const u8, target: []const u8, headers: []const Header) io.Error!void {
    w.print($"{method} {target} HTTP/1.1\r\n") catch |err| return err;
    for (headers) |h| (w.print($"{h.name}: {h.value}\r\n") catch |err| return err);
    w.write("\r\n") catch |err| return err;
}

// ---------------------------------------------------------------- 测试

test "http 的头：请求行、头字段、分帧和连接，大小写、空白、单独的 LF" {
    var h: Head = .{};
    parse_request("\r\nPOST /up?x=1 HTTP/1.1\r\nHost: a.example\r\ncontent-LENGTH:  12 \r\nX-Empty:\r\nConnection: Keep-Alive, close\nExpect: 100-continue\r\n\r\n", &h) catch |err| return err;
    #expect(h.method == .post and h.target == "/up?x=1" and h.version == .http11) catch |err| return err;
    #expect(h.get("host").? == "a.example" and h.get("x-empty").? == "" and h.get("nope") == null) catch |err| return err;
    #expect(h.content_length.? == 12 and !h.chunked and !h.keep_alive and h.expect_continue) catch |err| return err;
    parse_request("GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n", &h) catch |err| return err;
    #expect(h.version == .http10 and h.keep_alive and h.content_length == null) catch |err| return err;
    parse_request("PURGE * HTTP/1.1\r\nTransfer-Encoding: gzip, chunked\r\n\r\n", &h) catch |err| return err;
    #expect(h.method == .other and h.method_text == "PURGE" and h.chunked) catch |err| return err;
    parse_response("HTTP/1.1 404 Not Found\r\nContent-Length: 5, 5\r\nContent-Encoding: gzip\r\n\r\n", &h) catch |err| return err;
    #expect(h.status == 404 and h.reason == "Not Found" and h.content_length.? == 5 and h.encoding == .gzip) catch |err| return err;
    parse_response("HTTP/1.1 204\r\n\r\n", &h) catch |err| return err;
    #expect(h.status == 204 and h.reason == "") catch |err| return err;
}

fn request_error(s: []const u8) []const u8 {
    var h: Head = .{};
    parse_request(s, &h) catch |e| return #error_name(e);
    return "ok";
}

test "http 的头：走私和注入的写法都报错" {
    #expect(request_error("GET / HTTP/1.1\r\nHost : x\r\n\r\n") == "bad_header") catch |err| return err; // 名字后面有空白
    #expect(request_error("GET / HTTP/1.1\r\nA: b\r\n c\r\n\r\n") == "bad_header") catch |err| return err; // 折行
    #expect(request_error("GET / HTTP/1.1\r\nA: b\rc\r\n\r\n") == "bad_header") catch |err| return err;
    #expect(request_error("POST / HTTP/1.1\r\nContent-Length: 3\r\nContent-Length: 4\r\n\r\n") == "bad_content_length") catch |err| return err;
    #expect(request_error("POST / HTTP/1.1\r\nContent-Length: +3\r\n\r\n") == "bad_content_length") catch |err| return err;
    #expect(request_error("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\nContent-Length: 3\r\n\r\n") == "bad_transfer_encoding") catch |err| return err;
    #expect(request_error("POST / HTTP/1.1\r\nTransfer-Encoding: chunked, gzip\r\n\r\n") == "bad_transfer_encoding") catch |err| return err;
    #expect(request_error("GET / HTTP/2.0\r\n\r\n") == "bad_version") catch |err| return err;
    #expect(request_error("GET /a b HTTP/1.1\r\n\r\n") == "bad_request_line") catch |err| return err;
    #expect(request_error("G(T / HTTP/1.1\r\n\r\n") == "bad_request_line") catch |err| return err;
    #expect(if (check_header(.{ .name = "X", .value = "a\r\nSet-Cookie: x" })) |_| false else |_| true) catch |err| return err;
}

test "http 的 Date 头" {
    var buf: [29]u8 = undefined;
    #expect(http_date(&buf, 784111777) == "Sun, 06 Nov 1994 08:49:37 GMT") catch |err| return err;
    #expect(http_date(&buf, 0) == "Thu, 01 Jan 1970 00:00:00 GMT") catch |err| return err;
    #expect(http_date(&buf, 951782400) == "Tue, 29 Feb 2000 00:00:00 GMT") catch |err| return err;
}

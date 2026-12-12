//*
HTTP/1.1 客户端：解析 URL、查地址、连上、发请求、读响应头；正文边读边给（自己是 io.Reader），gzip / deflate 的自动解开（std.compress）。
跟着 301 / 302 / 303 / 307 / 308 走（303、以及 301 / 302 的 POST 之后改成不带正文的 GET，同浏览器和 curl），最多 max_redirects 次。

    var c = http.Client{ .io = io.blocking(), .a = a };
    const page = try c.get("http://example.com/", 1 << 20);

    const resp = try c.fetch("http://example.com/up", .{ .method = .post, .body = data });
    defer resp.deinit();
    if (resp.head.status != 200) …
    const n = try resp.reader().read(&buf);

https 的经 std.tls（TLS 1.3，系统的根证书）。现在一个请求一个连接（发 Connection: close，读到对面关为止也能分帧）；连接复用还没做。
*//

import std.core.io;
import std.core.mem;
import std.core.text;
import std.core.collections.{List};
import std.compress;
import std.tls;
import std.crypto;
import std.core.base64;
import .websocket.{WebSocket, accept_key};
import .head.{Head, Header, Method, Error, parse_response, check_header, method_name};
import .body.{Input, BodyReader, Framing};

pub const Url = struct {
    scheme: []const u8, // 小写以前的原样（比较时不分大小写）
    host: []const u8, // IPv6 不带方括号
    port: u16,
    target: []const u8, // 路径和查询（没写是 "/"），不含 #片段
    ipv6: bool = false,
};

// scheme://[用户@]主机[:端口][/路径][?查询][#片段]；端口默认 http 80、https 443
pub fn parse_url(s: []const u8) Error!Url {
    const sep = mem.index_of_slice(s, "://") orelse return error.bad_url;
    const scheme = s[0..sep];
    if (scheme.len == 0) return error.bad_url;
    var rest = s[sep + 3 ..];
    if (mem.index_of(rest, '#')) |h| rest = rest[0..h];
    const path_at = index_of_any(rest, "/?") orelse rest.len;
    var authority = rest[0..path_at];
    var target = rest[path_at..];
    if (target.len == 0) target = "/";
    if (mem.index_of(authority, '@')) |at| authority = authority[at + 1 ..];
    var url = Url{ .scheme = scheme, .host = authority, .port = 0, .target = target };
    var port_text: []const u8 = "";
    if (authority.len > 0 and authority[0] == '[') {
        const close = mem.index_of(authority, ']') orelse return error.bad_url;
        url.host = authority[1..close];
        url.ipv6 = true;
        if (close + 1 < authority.len) {
            if (authority[close + 1] != ':') return error.bad_url;
            port_text = authority[close + 2 ..];
        }
    } else if (mem.index_of(authority, ':')) |colon| {
        url.host = authority[0..colon];
        port_text = authority[colon + 1 ..];
    }
    if (url.host.len == 0) return error.bad_url;
    if (port_text.len > 0) {
        var p: u32 = 0;
        for (port_text) |c| {
            if (c < '0' or c > '9') return error.bad_url;
            p = p * 10 + (c - '0');
            if (p > 65535) return error.bad_url;
        }
        url.port = p as u16;
    } else {
        url.port = if (text.eql_ignore_case_ascii(scheme, "https") or text.eql_ignore_case_ascii(scheme, "wss")) 443 else 80;
    }
    return url;
}

fn index_of_any(s: []const u8, chars: []const u8) ?usize {
    for (s, 0..) |c, i| {
        if (mem.index_of(chars, c) != null) return i;
    }
    return null;
}

pub const FetchOptions = struct {
    method: Method = .get,
    headers: []const Header = &.{}, // 别的头（Host、Content-Length、Connection 这里会写）
    body: ?[]const u8 = null,
    decompress: bool = true, // 发 Accept-Encoding: gzip, deflate，回来的自动解开
    max_redirects: u8 = 5,
    max_head: usize = 16 * 1024,
    tls_diagnostics: ?*tls.Diagnostics = null, // HTTPS 握手失败（tls_failed）时具体的原因
    websocket_key: []const u8 = "", // 内部用：Client.websocket 的握手（发升级的头、停在 101）
};

pub const Client = struct {
    io: io.Io,
    a: mem.Allocator,

    // 发一个请求，返回响应（头读完了，正文还在连接上）；用完 deinit
    pub fn fetch(self: *const Client, url_text: []const u8, opts: FetchOptions) Error!*Response {
        var url = try parse_url(url_text);
        var method = opts.method;
        var send_body = opts.body;
        var redirects: u8 = 0;
        // 重定向的目标拼在这里（Location 可能是相对的）
        var location: [2048]u8 = undefined;
        while (true) {
            const resp = try self.send(url, method, send_body, opts);
            const status = resp.head.status;
            const redirect = status == 301 or status == 302 or status == 303 or status == 307 or status == 308;
            const loc = resp.head.get("location");
            if (!redirect or loc == null or opts.max_redirects == 0) return resp;
            if (redirects == opts.max_redirects) {
                resp.deinit();
                return error.too_many_redirects;
            }
            redirects += 1;
            const next = resolve(&location, url, loc.?) catch |e| {
                resp.deinit();
                return e;
            };
            resp.deinit();
            url = try parse_url(next);
            if (status == 303 or ((status == 301 or status == 302) and method == .post)) {
                method = .get;
                send_body = null;
            }
        }
    }

    // 连上一个 WebSocket（ws:// 或者 wss://）：HTTP 的升级握手（RFC 6455 第 4.1 节），对面回 101 且 Sec-WebSocket-Accept 对得上
    pub fn websocket(self: *const Client, url_text: []const u8, opts: FetchOptions) Error!WebSocket {
        var url = try parse_url(url_text);
        if (text.eql_ignore_case_ascii(url.scheme, "ws")) url.scheme = "http"
        else if (text.eql_ignore_case_ascii(url.scheme, "wss")) url.scheme = "https"
        else return error.unsupported_scheme;
        var raw: [16]u8 = undefined;
        crypto.random_bytes(&raw);
        var kb: [24]u8 = undefined;
        const key = base64.encode(&kb, &raw);
        var o = opts;
        o.websocket_key = key;
        o.decompress = false;
        const resp = try self.send(url, .get, null, o);
        var acc: [28]u8 = undefined;
        const want = accept_key(&acc, key);
        const ok = resp.head.status == 101 and has_token(resp.head.get("upgrade") orelse "", "websocket") and
            has_token(resp.head.get("connection") orelse "", "upgrade") and (resp.head.get("sec-websocket-accept") orelse "") == want;
        if (!ok) {
            resp.deinit();
            return error.websocket_handshake;
        }
        resp.body = BodyReader.init(&resp.input, .until_close, 0);
        const w = if (resp.tls) |*t| t.writer() else resp.conn.writer();
        return .{ .a = self.a, .r = resp.body.reader(), .w = w, .client = true, .on_deinit = .{ .ctx = resp, .f = release_response } };
    }

    // GET 一个 URL，正文整个读进来（超过 limit 是 body_too_large）；状态码不看（要看的用 fetch）
    pub fn get(self: *const Client, url: []const u8, limit: usize) Error![]u8 {
        const resp = try self.fetch(url, .{});
        defer resp.deinit();
        return resp.read_all(self.a, limit);
    }

    fn send(self: *const Client, url: Url, method: Method, body: ?[]const u8, opts: FetchOptions) Error!*Response {
        const https = text.eql_ignore_case_ascii(url.scheme, "https");
        if (!https and !text.eql_ignore_case_ascii(url.scheme, "http")) return error.unsupported_scheme;
        for (opts.headers) |h| try check_header(h);
        const addrs = io.lookup(self.io, self.a, url.host, url.port) catch return error.connect_failed;
        defer mem.free(self.a, addrs);
        var sock: ?io.TcpStream = null;
        for (addrs) |addr| {
            sock = io.TcpStream.connect(self.io, addr) catch continue;
            break;
        }
        const s = sock orelse return error.connect_failed;
        const resp = mem.create(self.a, Response) catch {
            s.close(self.io);
            return error.out_of_memory;
        };
        const buf = mem.alloc(self.a, u8, opts.max_head) catch {
            s.close(self.io);
            mem.destroy(self.a, resp);
            return error.out_of_memory;
        };
        resp.* = .{ .a = self.a, .conn = io.stream(s, self.io), .input = undefined, .body = undefined };
        resp.input = .{ .r = resp.conn.reader(), .buf = buf };
        if (https) {
            // 系统的根证书只在握手时要：握完就放
            var store = tls.RootStore.system(self.a) catch {
                resp.deinit();
                return error.tls_failed;
            };
            defer store.deinit();
            const roots = store.roots();
            resp.tls = tls.Client.init(self.a, resp.conn.reader(), resp.conn.writer(), .{ .host = url.host, .roots = &roots, .alpn = &.{"http/1.1"}, .diagnostics = opts.tls_diagnostics }) catch {
                resp.deinit();
                return error.tls_failed;
            };
            resp.input.r = resp.tls.?.reader();
        }
        errdefer resp.deinit();
        // 请求头一次写出去
        var head_buf: [4096]u8 = undefined;
        var hw = io.FixedWriter.init(&head_buf);
        const w = hw.writer();
        const mname = if (method == .other) "GET" else method_name(method);
        const ipv6_open = if (url.ipv6) "[" else "";
        const ipv6_close = if (url.ipv6) "]" else "";
        w.print($"{mname} {url.target} HTTP/1.1\r\nHost: {ipv6_open}{url.host}{ipv6_close}") catch return error.bad_url;
        if (url.port != (if (https) 443 else 80)) w.print($":{url.port}") catch return error.bad_url;
        const upgrade = opts.websocket_key.len > 0;
        if (upgrade) {
            w.print($"\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {opts.websocket_key}\r\n") catch return error.bad_url;
        } else {
            w.write("\r\nConnection: close\r\n") catch return error.bad_url;
            if (opts.decompress and !has(opts.headers, "accept-encoding")) w.write("Accept-Encoding: gzip, deflate\r\n") catch return error.bad_url;
        }
        if (body) |b| w.print($"Content-Length: {b.len}\r\n") catch return error.bad_url;
        const cw = if (resp.tls) |*t| t.writer() else resp.conn.writer();
        cw.write(hw.written()) catch return error.write_failed;
        for (opts.headers) |h| cw.print($"{h.name}: {h.value}\r\n") catch return error.write_failed;
        cw.write("\r\n") catch return error.write_failed;
        if (body) |b| cw.write(b) catch return error.write_failed;
        // 响应头（1xx 的跳过）
        while (true) {
            const head_text = (try resp.input.read_head()) orelse return error.truncated;
            try parse_response(head_text, &resp.head);
            if (resp.head.status >= 200 or (upgrade and resp.head.status == 101)) break;
        }
        const st = resp.head.status;
        const framing: Framing = if (method == .head or st == 204 or st == 304) .none
            else if (resp.head.chunked) .chunked
            else if (resp.head.content_length != null) .length
            else .until_close;
        resp.body = BodyReader.init(&resp.input, framing, resp.head.content_length orelse 0);
        if (opts.decompress and framing != .none and (resp.head.encoding == .gzip or resp.head.encoding == .deflate)) {
            resp.decomp = compress.Decompressor.init(self.a, resp.body.reader(), if (resp.head.encoding == .gzip) .gzip else .zlib) catch return error.out_of_memory;
        }
        return resp;
    }
};

fn release_response(p: *anyopaque) void {
    (p as *Response).deinit();
}

// 逗号分开的一串里有 token（不分大小写）
fn has_token(value: []const u8, token: []const u8) bool {
    var it = value;
    while (it.len > 0) {
        const comma = mem.index_of(it, ',');
        const one = mem.trim(if (comma) |c| it[0..c] else it, " \t");
        if (text.eql_ignore_case_ascii(one, token)) return true;
        it = if (comma) |c| it[c + 1 ..] else "";
    }
    return false;
}

fn has(headers: []const Header, name: []const u8) bool {
    for (headers) |h| {
        if (text.eql_ignore_case_ascii(h.name, name)) return true;
    }
    return false;
}

// 重定向的 Location 拼成完整的 URL：绝对的照用，/ 开头的换掉路径，别的接在当前路径的目录后面
fn resolve(buf: *[2048]u8, base: Url, loc: []const u8) Error![]const u8 {
    if (mem.index_of_slice(loc, "://") != null) return loc;
    var w = io.FixedWriter.init(buf);
    const ww = w.writer();
    const ipv6_open = if (base.ipv6) "[" else "";
    const ipv6_close = if (base.ipv6) "]" else "";
    ww.print($"{base.scheme}://{ipv6_open}{base.host}{ipv6_close}:{base.port}") catch return error.bad_url;
    if (loc.len > 0 and loc[0] == '/') {
        ww.write(loc) catch return error.bad_url;
    } else {
        const path = base.target[0 .. index_of_any(base.target, "?") orelse base.target.len];
        var dir = path.len;
        while (dir > 0 and path[dir - 1] != '/') dir -= 1;
        ww.write(path[0..dir]) catch return error.bad_url;
        ww.write(loc) catch return error.bad_url;
    }
    return w.written();
}

pub const Response = struct {
    a: mem.Allocator,
    head: Head = .{},
    conn: io.Stream(io.TcpStream),
    input: Input,
    body: BodyReader,
    decomp: ?compress.Decompressor = null,
    tls: ?tls.Client = null, // HTTPS 的：连接上的读写都经它

    // 正文（gzip / deflate 的已经解开）
    pub fn reader(self: *Response) io.Reader {
        if (self.decomp) |*d| return d.reader();
        return self.body.reader();
    }

    // 正文整个读进来（超过 limit 是 body_too_large）
    pub fn read_all(self: *Response, a: mem.Allocator, limit: usize) Error![]u8 {
        if (self.decomp == null) return self.body.read_all(a, limit);
        const d = &self.decomp.?;
        var list: List(u8) = .{};
        errdefer list.deinit(a);
        while (true) {
            list.ensure_capacity(a, list.items.len + 16384) catch return error.out_of_memory;
            const n = d.read(list.items.ptr[list.items.len..list.cap]) catch |e| {
                if (self.body.failure) |f| return f; // 连接上的错（断了、分块写错了）
                return if (e == error.out_of_memory) error.out_of_memory else error.bad_encoding;
            };
            if (n == 0) break;
            list.items = list.items.ptr[0 .. list.items.len + n];
            if (list.items.len > limit) return error.body_too_large;
        }
        return list.to_owned_slice(a) catch return error.out_of_memory;
    }

    pub fn deinit(self: *Response) void {
        if (self.decomp) |*d| d.deinit();
        if (self.tls) |*t| {
            t.close();
            t.deinit();
        }
        self.conn.s.close(self.conn.io);
        mem.free(self.a, self.input.buf);
        mem.destroy(self.a, self);
    }
};

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.core.thread;
import std.core.fmt;
import .server.{Server, Request};

// 测试用的服务器：一个个接连接，按路径回；收到 /quit 就停
fn test_server(l: io.TcpListener) void {
    const a = mem.c_allocator();
    const fs = io.blocking();
    var quit = false;
    while (!quit) {
        const s = l.accept(fs) catch return;
        var conn = io.stream(s, fs);
        var srv = Server.init(a, conn.reader(), conn.writer(), .{}) catch return;
        while (srv.next() catch null) |req| {
            if (req.head.target == "/quit") quit = true;
            route(a, req) catch {};
        }
        srv.deinit();
        s.close(fs);
    }
}

fn route(a: mem.Allocator, req: *Request) !void {
    const t = req.head.target;
    if (t == "/hello") return req.respond(200, &.{.{ .name = "Content-Type", .value = "text/plain" }}, "hello");
    if (t == "/gzip") {
        const z = try compress.compress(a, "zipped body, zipped body, zipped body", .{ .container = .gzip });
        defer mem.free(a, z);
        return req.respond(200, &.{.{ .name = "Content-Encoding", .value = "gzip" }}, z);
    }
    if (t == "/echo") {
        const b = try req.read_all(a, 1 << 20);
        defer mem.free(a, b);
        return req.respond(200, &.{}, b);
    }
    if (t == "/ws") { // WebSocket 回显：文字回文字、二进制回二进制，对面关了就完
        var ws = try req.websocket(null);
        defer ws.deinit();
        while (try ws.receive()) |m| {
            defer m.deinit(a);
            if (m.kind == .text) try ws.send_text(m.data) else try ws.send_binary(m.data);
        }
        return;
    }
    if (t == "/old") return req.respond(302, &.{.{ .name = "Location", .value = "/hello" }}, "");
    if (t == "/dir/loop") return req.respond(302, &.{.{ .name = "Location", .value = "loop" }}, "");
    if (t == "/chunks") {
        const w = try req.respond_stream(200, &.{});
        try w.write("a");
        try w.write("bc");
        return w.finish();
    }
    return req.respond(404, &.{}, "");
}

test "http 客户端：经本机的 TCP 连自己的服务器——取正文、gzip 自动解开、POST 回显、跟着重定向走、分块、404、重定向转圈报错" {
    const a = testing.allocator();
    const fs = io.blocking();
    const l = try io.TcpListener.listen(fs, io.Address.localhost(0));
    defer l.close(fs);
    const port = try l.port();
    var t = try thread.spawn(a, .{}, test_server, .{l});
    var c = Client{ .io = fs, .a = a };
    var quit_url: [64]u8 = undefined;
    const quit = try fmt.buf_print(&quit_url, $"http://127.0.0.1:{port}/quit");
    defer {
        if (c.fetch(quit, .{})) |r| r.deinit() else |_| {}
        t.join();
    }
    var ub: [64]u8 = undefined;
    const hello = try c.get(try fmt.buf_print(&ub, $"http://127.0.0.1:{port}/hello"), 1024);
    defer mem.free(a, hello);
    try #expect(hello == "hello");
    const unzipped = try c.get(try fmt.buf_print(&ub, $"http://localhost:{port}/gzip"), 1024);
    defer mem.free(a, unzipped);
    try #expect(unzipped == "zipped body, zipped body, zipped body");
    const echo = try c.fetch(try fmt.buf_print(&ub, $"http://127.0.0.1:{port}/echo"), .{ .method = .post, .body = "posted data" });
    defer echo.deinit();
    try #expect(echo.head.status == 200);
    const back = try echo.read_all(a, 1024);
    defer mem.free(a, back);
    try #expect(back == "posted data");
    const moved = try c.get(try fmt.buf_print(&ub, $"http://127.0.0.1:{port}/old"), 1024);
    defer mem.free(a, moved);
    try #expect(moved == "hello");
    const chunks = try c.get(try fmt.buf_print(&ub, $"http://127.0.0.1:{port}/chunks"), 1024);
    defer mem.free(a, chunks);
    try #expect(chunks == "abc");
    const missing = try c.fetch(try fmt.buf_print(&ub, $"http://127.0.0.1:{port}/nope"), .{});
    defer missing.deinit();
    try #expect(missing.head.status == 404);
    try #expect(if (c.fetch(try fmt.buf_print(&ub, $"http://127.0.0.1:{port}/dir/loop"), .{ .max_redirects = 2 })) |r| blk: {
        r.deinit();
        break :blk false;
    } else |e| e == error.too_many_redirects);
}

test "WebSocket：经本机的 TCP 连自己的服务器——文字、100 KB 的二进制（64 位的长度）、ping、关闭握手；不是升级的请求回 400" {
    const a = testing.allocator();
    const fs = io.blocking();
    const l = try io.TcpListener.listen(fs, io.Address.localhost(0));
    defer l.close(fs);
    const port = try l.port();
    var t = try thread.spawn(a, .{}, test_server, .{l});
    var c = Client{ .io = fs, .a = a };
    var quit_url: [64]u8 = undefined;
    const quit = try fmt.buf_print(&quit_url, $"http://127.0.0.1:{port}/quit");
    defer {
        if (c.fetch(quit, .{})) |r| r.deinit() else |_| {}
        t.join();
    }
    var ub: [64]u8 = undefined;
    var ws = try c.websocket(try fmt.buf_print(&ub, $"ws://127.0.0.1:{port}/ws"), .{});
    defer ws.deinit();
    try ws.send_text("hello websocket");
    const m1 = (try ws.receive()).?;
    defer m1.deinit(a);
    try #expect(m1.kind == .text and m1.data == "hello websocket");
    var big: List(u8) = .{};
    defer big.deinit(a);
    for (0..100000) |i| try big.push(a, #trunc(u8, i * 13));
    try ws.ping("are you there");
    try ws.send_binary(big.items);
    const m2 = (try ws.receive()).?; // 对面的 pong 跳过了
    defer m2.deinit(a);
    try #expect(m2.kind == .binary and m2.data == big.items);
    try ws.close(1000, "bye");
    try #expect((try ws.receive()) == null and ws.close_code.? == 1000);
    const plain = try c.fetch(try fmt.buf_print(&ub, $"http://127.0.0.1:{port}/ws"), .{});
    defer plain.deinit();
    try #expect(plain.head.status == 400);
}

test "http 客户端：URL 的各种写法" {
    const u = try parse_url("http://user@[::1]:8080/a/b?x=1#frag");
    try #expect(u.host == "::1" and u.ipv6 and u.port == 8080 and u.target == "/a/b?x=1");
    const v = try parse_url("HTTPS://example.com?q");
    try #expect(v.port == 443 and v.target == "?q" and v.host == "example.com");
    const w = try parse_url("http://h");
    try #expect(w.port == 80 and w.target == "/");
    try #expect(if (parse_url("example.com/x")) |_| false else |_| true);
    try #expect(if (parse_url("http://h:99999/")) |_| false else |_| true);
    var buf: [2048]u8 = undefined;
    try #expect((try resolve(&buf, try parse_url("http://h:8/a/b/c?q"), "d")) == "http://h:8/a/b/d");
    try #expect((try resolve(&buf, try parse_url("http://h/a/b"), "/x")) == "http://h:80/x");
    try #expect((try resolve(&buf, try parse_url("http://h/"), "http://o/y")) == "http://o/y");
}

//*
HTTP/1.1 客户端：解析 URL、查地址、连上、发请求、读响应头；正文边读边给（自己是 io.Reader），gzip / deflate / zstd 的自动解开（std.compress）。
跟着 301 / 302 / 303 / 307 / 308 走（303、以及 301 / 302 的 POST 之后改成不带正文的 GET，同浏览器和 curl），最多 max_redirects 次。

    var c = http.Client{ .io = io.blocking(), .a = a };
    const page = try c.get("http://example.com/", 1 << 20);

    const resp = try c.fetch("http://example.com/up", .{ .method = .post, .body = data });
    // 用完后调用 resp.deinit()，提前返回也要释放。
    if (resp.head.status != 200) …
    const n = try resp.reader().read(&buf);

https 的经 std.tls（TLS 1.3，系统的根证书）。Client 给了 pool 就复用连接（keep-alive），不给是一个请求一个连接（发 Connection: close）。
*//

import std.io;
import std.core.mem;
import std.core.text;
import std.thread.sync;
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
    const sep = s.index_of("://") orelse return error.bad_url;
    const scheme = s[0..sep];
    if (scheme.len == 0) return error.bad_url;
    var rest = s[sep + 3 ..];
    if (rest.index_of_byte('#')) |h| rest = rest[0..h];
    const path_at = index_of_any(rest, "/?") orelse rest.len;
    var authority = rest[0..path_at];
    var target = rest[path_at..];
    if (target.len == 0) target = "/";
    if (authority.index_of_byte('@')) |at| authority = authority[at + 1 ..];
    var url = Url{ .scheme, .host = authority, .port = 0, .target };
    var port_text: []const u8 = "";
    if (authority.len > 0 and authority[0] == '[') {
        const close = authority.index_of_byte(']') orelse return error.bad_url;
        url.host = authority[1..close];
        url.ipv6 = true;
        if (close + 1 < authority.len) {
            if (authority[close + 1] != ':') return error.bad_url;
            port_text = authority[close + 2 ..];
        }
    } else if (authority.index_of_byte(':')) |colon| {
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
        url.port = if (text.ascii.eql_ignore_case(scheme, "https") or text.ascii.eql_ignore_case(scheme, "wss")) 443 else 80;
    }
    return url;
}

fn index_of_any(s: []const u8, chars: []const u8) ?usize {
    for (s, 0..) |c, i| {
        if (chars.index_of_byte(c) != null) return i;
    }
    return null;
}

pub const FetchOptions = struct {
    method: Method = .get,
    headers: []const Header = &.{}, // 别的头（Host、Content-Length、Connection 这里会写）
    body: ?[]const u8 = null,
    decompress: bool = true, // 发 Accept-Encoding: gzip, deflate, zstd，回来的自动解开
    max_redirects: u8 = 5,
    max_head: usize = 16 * 1024,
    tls_diagnostics: ?*tls.Diagnostics = null, // HTTPS 握手失败（tls_failed）时具体的原因
    roots: ?*const tls.x509.Roots = null, // HTTPS 信任的根证书（不给是系统的；自己的 CA、测试用）
    websocket_key: []const u8 = "", // 内部用：Client.websocket 的握手（发升级的头、停在 101）
};

pub const Client = struct {
    io: io.Io,
    a: mem.Allocator,
    pool: ?*Pool = null, // 给了就复用连接（keep-alive）；不给是一个请求一个连接

    // 发一个请求，返回响应（头读完了，正文还在连接上）；用完 deinit
    pub fn fetch(self: *const Client, url_text: []const u8, opts: FetchOptions) Error!*Response {
        var url = parse_url(url_text) catch |err| return err;
        var method = opts.method;
        var send_body = opts.body;
        var redirects: u8 = 0;
        // 重定向的目标拼在这里（Location 可能是相对的）
        var location: [2048]u8 = undefined;
        while (true) {
            const resp = self.send(url, method, send_body, opts) catch |err| return err;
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
            url = parse_url(next) catch |err| return err;
            if (status == 303 or ((status == 301 or status == 302) and method == .post)) {
                method = .get;
                send_body = null;
            }
        }
    }

    // 连上一个 WebSocket（ws:// 或者 wss://）：HTTP 的升级握手（RFC 6455 第 4.1 节），对面回 101 且 Sec-WebSocket-Accept 对得上
    pub fn websocket(self: *const Client, url_text: []const u8, opts: FetchOptions) Error!WebSocket {
        var url = parse_url(url_text) catch |err| return err;
        if (text.ascii.eql_ignore_case(url.scheme, "ws")) url.scheme = "http"
        else if (text.ascii.eql_ignore_case(url.scheme, "wss")) url.scheme = "https"
        else return error.unsupported_scheme;
        var raw: [16]u8 = undefined;
        crypto.random_bytes(&raw);
        var kb: [24]u8 = undefined;
        const key = base64.encode(&kb, &raw);
        var o = opts;
        o.websocket_key = key;
        o.decompress = false;
        const resp = self.send(url, .get, null, o) catch |err| return err;
        var acc: [28]u8 = undefined;
        const want = accept_key(&acc, key);
        const ok = resp.head.status == 101 and resp.head.has_token("upgrade", "websocket") and
            resp.head.has_token("connection", "upgrade") and (resp.head.get("sec-websocket-accept") orelse "") == want;
        if (!ok) {
            resp.deinit();
            return error.websocket_handshake;
        }
        resp.body = BodyReader.init(&resp.input, .until_close, 0);
        const w = if (resp.tls) |*t| t.writer() else resp.conn.writer();
        return .{ .a = self.a, .r = resp.body.reader(), .w, .client = true, .on_deinit = .{ .ctx = resp, .f = release_response } };
    }

    // GET 一个 URL，正文整个读进来（超过 limit 是 body_too_large）；状态码不看（要看的用 fetch）
    pub fn get(self: *const Client, url: []const u8, limit: usize) Error![]u8 {
        const resp = self.fetch(url, .{}) catch |err| return err;
        const exit_value: Error![]u8 = resp.read_all(self.a, limit);
        resp.deinit();
        return exit_value;
    }

    fn send(self: *const Client, url: Url, method: Method, body: ?[]const u8, opts: FetchOptions) Error!*Response {
        const https = text.ascii.eql_ignore_case(url.scheme, "https");
        if (!https and !text.ascii.eql_ignore_case(url.scheme, "http")) return error.unsupported_scheme;
        for (opts.headers) |h| (check_header(h) catch |err| return err);
        const upgrade = opts.websocket_key.len > 0;
        // 先用池里的连接；对面在空闲时关了（写不出去、一个字节都没回）就换一个新连的再发一次
        if (self.pool) |pool| {
            if (!upgrade) {
                if (pool.take(https, url.host, url.port)) |resp| {
                    if (self.exchange(resp, url, https, method, body, opts)) |_| return resp else |e| {
                        const stale = resp.stale;
                        resp.pool = null;
                        resp.deinit();
                        if (!stale) return e;
                    }
                }
            }
        }
        const resp = self.connect(url, https, opts) catch |err| return err;
        const rollback: Fn() void = || => {
            resp.pool = null; // 没成：正文还没准备好，不能放回池里
            resp.deinit();
        };
        const outcome: Error!*Response = finish_value: {
            if (!upgrade) resp.pool = self.pool;
            self.exchange(resp, url, https, method, body, opts) catch |err| break :finish_value err;
            break :finish_value resp;
        };
        if (outcome) |_| {} else |_| { rollback(); }
        return outcome;
    }

    // 新连一个（https 的握 TLS）
    fn connect(self: *const Client, url: Url, https: bool, opts: FetchOptions) Error!*Response {
        if (url.host.len > 255) return error.bad_url;
        const addrs = io.lookup(self.io, self.a, url.host, url.port) catch return error.connect_failed;
        const outcome: Error!*Response = finish_value: {
            var sock: ?io.TcpStream = null;
            for (addrs) |addr| {
                sock = io.TcpStream.connect(self.io, addr) catch continue;
                break;
            }
            const s = sock orelse break :finish_value error.connect_failed;
            const resp = mem.create(self.a, Response) catch {
                s.close(self.io);
                break :finish_value error.out_of_memory;
            };
            const buf = mem.alloc(self.a, u8, opts.max_head) catch {
                s.close(self.io);
                mem.destroy(self.a, resp);
                break :finish_value error.out_of_memory;
            };
            resp.* = .{ .a = self.a, .conn = io.stream(s, self.io), .input = undefined, .body = undefined, .https, .port = url.port };
            resp.input = .{ .r = resp.conn.reader(), .buf };
            mem.copy(resp.host_buf[0..url.host.len], url.host);
            resp.host_len = url.host.len;
            if (https) {
                // 系统的根证书只在握手时要：握完就放（给了 roots 就用给的）
                var store = tls.RootStore.init(self.a);
                var sys_roots: tls.x509.Roots = undefined;
                if (opts.roots == null) {
                    store = tls.RootStore.system(self.a) catch {
                        resp.deinit();
                        store.deinit();
                        break :finish_value error.tls_failed;
                    };
                    sys_roots = store.roots();
                }
                const roots = opts.roots orelse &sys_roots;
                resp.tls = tls.Conn.connect(self.a, resp.conn.reader(), resp.conn.writer(), .{ .host = url.host, .roots, .alpn = &.{"http/1.1"}, .diagnostics = opts.tls_diagnostics }) catch {
                    resp.deinit();
                    store.deinit();
                    break :finish_value error.tls_failed;
                };
                resp.input.r = resp.tls.?.reader();
                store.deinit();
            }
            break :finish_value resp;
        };
        mem.free(self.a, addrs);
        return outcome;
    }

    // 在一个连接上发请求、读响应头、按分帧准备好正文。连接是从池里拿的、对面已经关了时 resp.stale 是真
    fn exchange(self: *const Client, resp: *Response, url: Url, https: bool, method: Method, body: ?[]const u8, opts: FetchOptions) Error!void {
        resp.stale = false;
        resp.head = .{};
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
            // 有池时连接留着（HTTP/1.1 默认就是），没有时说关
            w.write(if (resp.pool != null) "\r\n" else "\r\nConnection: close\r\n") catch return error.bad_url;
            if (opts.decompress and !has(opts.headers, "accept-encoding")) w.write("Accept-Encoding: gzip, deflate, zstd\r\n") catch return error.bad_url;
        }
        if (body) |b| w.print($"Content-Length: {b.len}\r\n") catch return error.bad_url;
        const cw = if (resp.tls) |*t| t.writer() else resp.conn.writer();
        resp.stale = true; // 写失败、一个字节都没回之前算对面关了
        cw.write(hw.written()) catch return error.write_failed;
        for (opts.headers) |h| cw.print($"{h.name}: {h.value}\r\n") catch return error.write_failed;
        cw.write("\r\n") catch return error.write_failed;
        if (body) |b| cw.write(b) catch return error.write_failed;
        cw.flush() catch return error.write_failed;
        // 响应头（1xx 的跳过）
        while (true) {
            const head_text = (resp.input.read_head() catch |err| return err) orelse return error.truncated;
            resp.stale = false;
            parse_response(head_text, &resp.head) catch |err| return err;
            if (resp.head.status >= 200 or (upgrade and resp.head.status == 101)) break;
        }
        const st = resp.head.status;
        const framing: Framing = if (method == .head or st == 204 or st == 304) .none
            else if (resp.head.chunked) .chunked
            else if (resp.head.content_length != null) .length
            else .until_close;
        resp.body = BodyReader.init(&resp.input, framing, resp.head.content_length orelse 0);
        if (opts.decompress and framing != .none) {
            switch (resp.head.encoding) {
                .gzip, .deflate => {
                    const d = compress.Decompressor.init(self.a, resp.body.reader(), if (resp.head.encoding == .gzip) .gzip else .zlib) catch return error.out_of_memory;
                    resp.decomp = .{ .deflate = d };
                },
                .zstd => resp.decomp = .{ .zstd = compress.zstd.Decompressor.init(self.a, resp.body.reader()) },
                else => {},
            }
        }
    }
};

// 空闲的连接（keep-alive）：按（http / https、主机、端口）配；几个线程能同时用
pub const Pool = struct {
    a: mem.Allocator,
    mu: sync.Mutex = .{},
    idle: List(*Response) = .{},
    max_idle: usize = 16,

    pub fn init(a: mem.Allocator) Pool {
        return .{ .a };
    }

    // 关掉所有空闲的连接
    pub fn deinit(self: *Pool) void {
        for (self.idle.items) |r| {
            r.pool = null;
            r.deinit();
        }
        self.idle.deinit(self.a);
    }

    // 现在空着的连接数
    pub fn idle_count(self: *Pool) usize {
        var g = self.mu.lock();
        const exit_value: usize = self.idle.items.len;
        g.deinit();
        return exit_value;
    }

    fn take(self: *Pool, https: bool, host: []const u8, port: u16) ?*Response {
        var g = self.mu.lock();
        const outcome: ?*Response = finish_value: {
            var i = self.idle.items.len;
            while (i > 0) {
                i -= 1;
                const r = self.idle.items[i];
                if (r.https == https and r.port == port and text.ascii.eql_ignore_case(r.host_buf[0..r.host_len], host)) {
                    _ = self.idle.remove(i);
                    break :finish_value r;
                }
            }
            break :finish_value null;
        };
        g.deinit();
        return outcome;
    }

    fn put(self: *Pool, r: *Response) bool {
        var g = self.mu.lock();
        const outcome: bool = finish_value: {
            if (self.idle.items.len >= self.max_idle) break :finish_value false;
            self.idle.push(self.a, r) catch break :finish_value false;
            break :finish_value true;
        };
        g.deinit();
        return outcome;
    }
};

fn release_response(p: *anyopaque) void {
    (p as *Response).deinit();
}

fn has(headers: []const Header, name: []const u8) bool {
    for (headers) |h| {
        if (text.ascii.eql_ignore_case(h.name, name)) return true;
    }
    return false;
}

// 重定向的 Location 拼成完整的 URL：绝对的照用，/ 开头的换掉路径，别的接在当前路径的目录后面
fn resolve(buf: *[2048]u8, base: Url, loc: []const u8) Error![]const u8 {
    if (loc.index_of("://") != null) return loc;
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

// 解开压缩的正文（Content-Encoding）
const Decoder = union(enum) {
    deflate: compress.Decompressor, // gzip、deflate（zlib 的容器）
    zstd: compress.zstd.Decompressor,

    fn reader(self: *Decoder) io.Reader {
        return switch (self.*) {
            else => |*d| d.reader(),
        };
    }

    fn deinit(self: *Decoder) void {
        switch (self.*) {
            else => |*d| d.deinit(),
        }
    }
};

pub const Response = struct {
    a: mem.Allocator,
    head: Head = .{},
    conn: io.Stream(io.TcpStream),
    input: Input,
    body: BodyReader,
    decomp: ?Decoder = null,
    tls: ?tls.Conn = null, // HTTPS 的：连接上的读写都经它
    pool: ?*Pool = null, // 用完了放回这里（对面说了 keep-alive、正文读完了）
    stale: bool = false,
    https: bool = false,
    port: u16 = 0,
    host_buf: [256]u8 = undefined,
    host_len: usize = 0,

    // 正文（gzip / deflate / zstd 的已经解开）
    pub fn reader(self: *Response) io.Reader {
        if (self.decomp) |*d| return d.reader();
        return self.body.reader();
    }

    // 正文整个读进来（超过 limit 是 body_too_large）
    pub fn read_all(self: *Response, a: mem.Allocator, limit: usize) Error![]u8 {
        if (self.decomp == null) return self.body.read_all(a, limit);
        const d = self.decomp.?.reader();
        var list: List(u8) = .{};
        const outcome: Error![]u8 = finish_value: {
            while (true) {
                list.ensure_capacity(a, list.items.len + 16384) catch break :finish_value error.out_of_memory;
                const n = d.read(list.items.ptr[list.items.len..list.cap]) catch |e| {
                    if (self.body.failure) |f| break :finish_value f; // 连接上的错（断了、分块写错了）
                    break :finish_value if (e == error.out_of_memory) error.out_of_memory else error.bad_encoding;
                };
                if (n == 0) break;
                list.items = list.items.ptr[0 .. list.items.len + n];
                if (list.items.len > limit) break :finish_value error.body_too_large;
            }
            break :finish_value list.to_owned_slice(a) catch break :finish_value error.out_of_memory;
        };
        if (outcome) |_| {} else |_| { list.deinit(a); }
        return outcome;
    }

    // 用完了：能复用的放回池里（对面说了 keep-alive、正文读完了或者剩得不多），别的关掉
    pub fn deinit(self: *Response) void {
        if (self.decomp) |*d| {
            d.deinit();
            self.decomp = null;
        }
        if (self.pool) |pool| {
            if (self.head.keep_alive and self.body.framing != .until_close and self.body.drain(64 * 1024)) {
                if (pool.put(self)) return;
            }
            self.pool = null;
        }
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
import std.thread;
import std.core.fmt;
import .server.{Server, Request};

// 测试用的服务器：一个个接连接，按路径回；收到 /quit 就停
fn test_server(l: io.TcpListener) void {
    const a = mem.c_allocator();
    const fs = io.blocking();
    var quit = false;
    var conn_no: u32 = 0;
    while (!quit) {
        const s = l.accept(fs) catch return;
        conn_no += 1;
        var conn = io.stream(s, fs);
        var srv = Server.init(a, conn.reader(), conn.writer(), .{}) catch return;
        while (srv.next() catch null) |req| {
            if (req.head.target == "/quit") quit = true;
            if (req.head.target == "/id") {
                var idb: [16]u8 = undefined;
                const id = fmt.buf_print(&idb, $"{conn_no}") catch "";
                req.respond(200, &.{}, id) catch {};
                continue;
            }
            route(a, req) catch {};
        }
        srv.deinit();
        s.close(fs);
    }
}

// "zstd body, zstd body, zstd body" 用 libzstd 3 级压的（std.compress 只有 zstd 的解压）
const hello_zst = [_]u8{ 0x28, 0xb5, 0x2f, 0xfd, 0x20, 0x1f, 0x8d, 0x00, 0x00, 0x58, 0x7a, 0x73, 0x74, 0x64, 0x20, 0x62, 0x6f, 0x64, 0x79, 0x2c, 0x20, 0x01, 0x00, 0xa6, 0x8b, 0x17 };

fn route(a: mem.Allocator, req: *Request) anyerror!void {
    const t = req.head.target;
    if (t == "/hello") return req.respond(200, &.{.{ .name = "Content-Type", .value = "text/plain" }}, "hello");
    if (t == "/gzip") {
        const z = compress.compress(a, "zipped body, zipped body, zipped body", .{ .container = .gzip }) catch |err| return err;
        const exit_value: anyerror!void = req.respond(200, &.{.{ .name = "Content-Encoding", .value = "gzip" }}, z);
        mem.free(a, z);
        return exit_value;
    }
    if (t == "/zstd") return req.respond(200, &.{.{ .name = "Content-Encoding", .value = "zstd" }}, &hello_zst);
    if (t == "/echo") {
        const b = req.read_all(a, 1 << 20) catch |err| return err;
        const exit_value: anyerror!void = req.respond(200, &.{}, b);
        mem.free(a, b);
        return exit_value;
    }
    if (t == "/ws") { // WebSocket 回显：文字回文字、二进制回二进制，对面关了就完
        var ws = req.websocket(null) catch |err| return err;
        while (ws.receive() catch |err| { ws.deinit(); return err; }) |m| {
            if (m.kind == .text) (ws.send_text(m.data) catch |err| { m.deinit(a); ws.deinit(); return err; }) else ws.send_binary(m.data) catch |err| { m.deinit(a); ws.deinit(); return err; };
            m.deinit(a);
        }
        ws.deinit();
        return;
    }
    if (t == "/old") return req.respond(302, &.{.{ .name = "Location", .value = "/hello" }}, "");
    if (t == "/dir/loop") return req.respond(302, &.{.{ .name = "Location", .value = "loop" }}, "");
    if (t == "/chunks") {
        const w = req.respond_stream(200, &.{}) catch |err| return err;
        w.write("a") catch |err| return err;
        w.write("bc") catch |err| return err;
        return w.finish();
    }
    return req.respond(404, &.{}, "");
}

test "http 客户端：经本机的 TCP 连自己的服务器——取正文、gzip / zstd 自动解开、POST 回显、跟着重定向走、分块、404、重定向转圈报错" {
    const a = testing.allocator();
    const fs = io.blocking();
    const l = io.TcpListener.listen(fs, io.Address.localhost(0)) catch |err| return err;
    const port = l.port() catch |err| { l.close(fs); return err; };
    var t = thread.spawn(a, .{}, test_server, .{l}) catch |err| { l.close(fs); return err; };
    var c = Client{ .io = fs, .a };
    var quit_url: [64]u8 = undefined;
    const quit = fmt.buf_print(&quit_url, $"http://127.0.0.1:{port}/quit") catch |err| { l.close(fs); return err; };
    const release: Fn() void = || => {
        if (c.fetch(quit, .{})) |r| r.deinit() else |_| {}
    };
    var ub: [64]u8 = undefined;
    const hello = c.get(fmt.buf_print(&ub, $"http://127.0.0.1:{port}/hello") catch |err| { release(); t.join(); l.close(fs); return err; }, 1024) catch |err| { release(); t.join(); l.close(fs); return err; };
    #expect(hello == "hello") catch |err| { mem.free(a, hello); release(); t.join(); l.close(fs); return err; };
    const unzipped = c.get(fmt.buf_print(&ub, $"http://localhost:{port}/gzip") catch |err| { mem.free(a, hello); release(); t.join(); l.close(fs); return err; }, 1024) catch |err| { mem.free(a, hello); release(); t.join(); l.close(fs); return err; };
    #expect(unzipped == "zipped body, zipped body, zipped body") catch |err| { mem.free(a, unzipped); mem.free(a, hello); release(); t.join(); l.close(fs); return err; };
    const unzstd = c.get(fmt.buf_print(&ub, $"http://localhost:{port}/zstd") catch |err| { mem.free(a, unzipped); mem.free(a, hello); release(); t.join(); l.close(fs); return err; }, 1024) catch |err| { mem.free(a, unzipped); mem.free(a, hello); release(); t.join(); l.close(fs); return err; };
    #expect(unzstd == "zstd body, zstd body, zstd body") catch |err| { mem.free(a, unzstd); mem.free(a, unzipped); mem.free(a, hello); release(); t.join(); l.close(fs); return err; };
    const echo = c.fetch(fmt.buf_print(&ub, $"http://127.0.0.1:{port}/echo") catch |err| { mem.free(a, unzstd); mem.free(a, unzipped); mem.free(a, hello); release(); t.join(); l.close(fs); return err; }, .{ .method = .post, .body = "posted data" }) catch |err| { mem.free(a, unzstd); mem.free(a, unzipped); mem.free(a, hello); release(); t.join(); l.close(fs); return err; };
    #expect(echo.head.status == 200) catch |err| { echo.deinit(); mem.free(a, unzstd); mem.free(a, unzipped); mem.free(a, hello); release(); t.join(); l.close(fs); return err; };
    const back = echo.read_all(a, 1024) catch |err| { echo.deinit(); mem.free(a, unzstd); mem.free(a, unzipped); mem.free(a, hello); release(); t.join(); l.close(fs); return err; };
    #expect(back == "posted data") catch |err| { mem.free(a, back); echo.deinit(); mem.free(a, unzstd); mem.free(a, unzipped); mem.free(a, hello); release(); t.join(); l.close(fs); return err; };
    const moved = c.get(fmt.buf_print(&ub, $"http://127.0.0.1:{port}/old") catch |err| { mem.free(a, back); echo.deinit(); mem.free(a, unzstd); mem.free(a, unzipped); mem.free(a, hello); release(); t.join(); l.close(fs); return err; }, 1024) catch |err| { mem.free(a, back); echo.deinit(); mem.free(a, unzstd); mem.free(a, unzipped); mem.free(a, hello); release(); t.join(); l.close(fs); return err; };
    #expect(moved == "hello") catch |err| { mem.free(a, moved); mem.free(a, back); echo.deinit(); mem.free(a, unzstd); mem.free(a, unzipped); mem.free(a, hello); release(); t.join(); l.close(fs); return err; };
    const chunks = c.get(fmt.buf_print(&ub, $"http://127.0.0.1:{port}/chunks") catch |err| { mem.free(a, moved); mem.free(a, back); echo.deinit(); mem.free(a, unzstd); mem.free(a, unzipped); mem.free(a, hello); release(); t.join(); l.close(fs); return err; }, 1024) catch |err| { mem.free(a, moved); mem.free(a, back); echo.deinit(); mem.free(a, unzstd); mem.free(a, unzipped); mem.free(a, hello); release(); t.join(); l.close(fs); return err; };
    #expect(chunks == "abc") catch |err| { mem.free(a, chunks); mem.free(a, moved); mem.free(a, back); echo.deinit(); mem.free(a, unzstd); mem.free(a, unzipped); mem.free(a, hello); release(); t.join(); l.close(fs); return err; };
    const missing = c.fetch(fmt.buf_print(&ub, $"http://127.0.0.1:{port}/nope") catch |err| { mem.free(a, chunks); mem.free(a, moved); mem.free(a, back); echo.deinit(); mem.free(a, unzstd); mem.free(a, unzipped); mem.free(a, hello); release(); t.join(); l.close(fs); return err; }, .{}) catch |err| { mem.free(a, chunks); mem.free(a, moved); mem.free(a, back); echo.deinit(); mem.free(a, unzstd); mem.free(a, unzipped); mem.free(a, hello); release(); t.join(); l.close(fs); return err; };
    const failed_with: ?anyerror = finish_value: {
        #expect(missing.head.status == 404) catch |err| break :finish_value err;
        #expect(if (c.fetch(fmt.buf_print(&ub, $"http://127.0.0.1:{port}/dir/loop") catch |err| break :finish_value err, .{ .max_redirects = 2 })) |r| blk: {
            r.deinit();
            break :blk false;
        } else |e| e == error.too_many_redirects) catch |err| break :finish_value err;
        break :finish_value null;
    };
    missing.deinit();
    mem.free(a, chunks);
    mem.free(a, moved);
    mem.free(a, back);
    echo.deinit();
    mem.free(a, unzstd);
    mem.free(a, unzipped);
    mem.free(a, hello);
    release(); t.join();
    l.close(fs);
    if (failed_with) |failure_value| return failure_value;
}

test "WebSocket：经本机的 TCP 连自己的服务器——文字、100 KB 的二进制（64 位的长度）、ping、关闭握手；不是升级的请求回 400" {
    const a = testing.allocator();
    const fs = io.blocking();
    const l = io.TcpListener.listen(fs, io.Address.localhost(0)) catch |err| return err;
    const port = l.port() catch |err| { l.close(fs); return err; };
    var t = thread.spawn(a, .{}, test_server, .{l}) catch |err| { l.close(fs); return err; };
    var c = Client{ .io = fs, .a };
    var quit_url: [64]u8 = undefined;
    const quit = fmt.buf_print(&quit_url, $"http://127.0.0.1:{port}/quit") catch |err| { l.close(fs); return err; };
    const release: Fn() void = || => {
        if (c.fetch(quit, .{})) |r| r.deinit() else |_| {}
    };
    var ub: [64]u8 = undefined;
    var ws = c.websocket(fmt.buf_print(&ub, $"ws://127.0.0.1:{port}/ws") catch |err| { release(); t.join(); l.close(fs); return err; }, .{}) catch |err| { release(); t.join(); l.close(fs); return err; };
    ws.send_text("hello websocket") catch |err| { ws.deinit(); release(); t.join(); l.close(fs); return err; };
    const m1 = (ws.receive() catch |err| { ws.deinit(); release(); t.join(); l.close(fs); return err; }).?;
    #expect(m1.kind == .text and m1.data == "hello websocket") catch |err| { m1.deinit(a); ws.deinit(); release(); t.join(); l.close(fs); return err; };
    var big: List(u8) = .{};
    for (0..100000) |i| (big.push(a, #trunc(u8, i * 13)) catch |err| { big.deinit(a); m1.deinit(a); ws.deinit(); release(); t.join(); l.close(fs); return err; });
    ws.ping("are you there") catch |err| { big.deinit(a); m1.deinit(a); ws.deinit(); release(); t.join(); l.close(fs); return err; };
    ws.send_binary(big.items) catch |err| { big.deinit(a); m1.deinit(a); ws.deinit(); release(); t.join(); l.close(fs); return err; };
    const m2 = (ws.receive() catch |err| { big.deinit(a); m1.deinit(a); ws.deinit(); release(); t.join(); l.close(fs); return err; }).?; // 对面的 pong 跳过了
    #expect(m2.kind == .binary and m2.data == big.items) catch |err| { m2.deinit(a); big.deinit(a); m1.deinit(a); ws.deinit(); release(); t.join(); l.close(fs); return err; };
    ws.close(1000, "bye") catch |err| { m2.deinit(a); big.deinit(a); m1.deinit(a); ws.deinit(); release(); t.join(); l.close(fs); return err; };
    #expect((ws.receive() catch |err| { m2.deinit(a); big.deinit(a); m1.deinit(a); ws.deinit(); release(); t.join(); l.close(fs); return err; }) == null and ws.close_code.? == 1000) catch |err| { m2.deinit(a); big.deinit(a); m1.deinit(a); ws.deinit(); release(); t.join(); l.close(fs); return err; };
    const plain = c.fetch(fmt.buf_print(&ub, $"http://127.0.0.1:{port}/ws") catch |err| { m2.deinit(a); big.deinit(a); m1.deinit(a); ws.deinit(); release(); t.join(); l.close(fs); return err; }, .{}) catch |err| { m2.deinit(a); big.deinit(a); m1.deinit(a); ws.deinit(); release(); t.join(); l.close(fs); return err; };
    #expect(plain.head.status == 400) catch |err| { plain.deinit(); m2.deinit(a); big.deinit(a); m1.deinit(a); ws.deinit(); release(); t.join(); l.close(fs); return err; };
    plain.deinit();
    m2.deinit(a);
    big.deinit(a);
    m1.deinit(a);
    ws.deinit();
    release(); t.join();
    l.close(fs);
}

test "http 客户端：连接池复用 keep-alive 的连接，没读完的正文读掉再放回去；不给池是一个请求一个连接" {
    const a = testing.allocator();
    const fs = io.blocking();
    const l = io.TcpListener.listen(fs, io.Address.localhost(0)) catch |err| return err;
    const port = l.port() catch |err| { l.close(fs); return err; };
    var t = thread.spawn(a, .{}, test_server, .{l}) catch |err| { l.close(fs); return err; };
    var plain = Client{ .io = fs, .a };
    var quit_url: [64]u8 = undefined;
    const quit = fmt.buf_print(&quit_url, $"http://127.0.0.1:{port}/quit") catch |err| { l.close(fs); return err; };
    const release: Fn() void = || => {
        if (plain.fetch(quit, .{})) |r| r.deinit() else |_| {}
    };
    // 测试的服务器一次只服务一个连接：池里空着的连接要先关掉，退出的请求才连得上
    var pool = Pool.init(a);
    var c = Client{ .io = fs, .a, .pool = &pool };
    var ub: [64]u8 = undefined;
    const id_url = fmt.buf_print(&ub, $"http://127.0.0.1:{port}/id") catch |err| { pool.deinit(); release(); t.join(); l.close(fs); return err; };
    const id1 = c.get(id_url, 64) catch |err| { pool.deinit(); release(); t.join(); l.close(fs); return err; };
    #expect(pool.idle_count() == 1) catch |err| { mem.free(a, id1); pool.deinit(); release(); t.join(); l.close(fs); return err; };
    const id2 = c.get(id_url, 64) catch |err| { mem.free(a, id1); pool.deinit(); release(); t.join(); l.close(fs); return err; };
    #expect(id1 == id2) catch |err| { mem.free(a, id2); mem.free(a, id1); pool.deinit(); release(); t.join(); l.close(fs); return err; }; // 同一个连接
    var hb: [64]u8 = undefined;
    const r = c.fetch(fmt.buf_print(&hb, $"http://127.0.0.1:{port}/hello") catch |err| { mem.free(a, id2); mem.free(a, id1); pool.deinit(); release(); t.join(); l.close(fs); return err; }, .{}) catch |err| { mem.free(a, id2); mem.free(a, id1); pool.deinit(); release(); t.join(); l.close(fs); return err; };
    r.deinit(); // 正文没读：替它读掉、放回去
    const id3 = c.get(id_url, 64) catch |err| { mem.free(a, id2); mem.free(a, id1); pool.deinit(); release(); t.join(); l.close(fs); return err; };
    #expect(id3 == id1) catch |err| { mem.free(a, id3); mem.free(a, id2); mem.free(a, id1); pool.deinit(); release(); t.join(); l.close(fs); return err; };
    pool.deinit();
    pool = Pool.init(a);
    const id4 = plain.get(id_url, 64) catch |err| { mem.free(a, id3); mem.free(a, id2); mem.free(a, id1); pool.deinit(); release(); t.join(); l.close(fs); return err; }; // 不给池：新连一个、用完关掉
    #expect(!(id4 == id1)) catch |err| { mem.free(a, id4); mem.free(a, id3); mem.free(a, id2); mem.free(a, id1); pool.deinit(); release(); t.join(); l.close(fs); return err; };
    mem.free(a, id4);
    mem.free(a, id3);
    mem.free(a, id2);
    mem.free(a, id1);
    pool.deinit();
    release(); t.join();
    l.close(fs);
}

// HTTPS 的服务器：TCP 上先 TLS（std.tls 的测试证书），再在它上面跑 http.Server；连接一个个接，收到 /quit 停
fn tls_server(l: io.TcpListener) void {
    const a = mem.c_allocator();
    const fs = io.blocking();
    const key = tls.ServerKey.from_pem(#embed_file("../tls/testdata/server_p256.key")) catch return;
    const chain = [1][]const u8{#embed_file("../tls/testdata/server_p256.der")};
    var quit = false;
    while (!quit) {
        const s = l.accept(fs) catch return;
        var conn = io.stream(s, fs);
        if (tls.Conn.accept(a, conn.reader(), conn.writer(), .{ .cert_chain = &chain, .key, .alpn = &.{"http/1.1"} })) |t| {
            var tc = t;
            var srv = Server.init(a, tc.reader(), tc.writer(), .{}) catch { tc.deinit(); return; };
            while (srv.next() catch null) |req| {
                if (req.head.target == "/quit") quit = true;
                req.respond(200, &.{}, "secure hello") catch {};
            }
            tc.close();
            srv.deinit();
            tc.deinit();
        } else |_| {}
        s.close(fs);
    }
}

test "https：我们的 HTTP 客户端经 TLS 连我们的 HTTP 服务器（自己给的根证书），连接池在 TLS 上也复用" {
    const a = testing.allocator();
    const fs = io.blocking();
    const l = io.TcpListener.listen(fs, io.Address.localhost(0)) catch |err| return err;
    const port = l.port() catch |err| { l.close(fs); return err; };
    var t = thread.spawn(a, .{}, tls_server, .{l}) catch |err| { l.close(fs); return err; };
    const root = tls.x509.Certificate.parse(#embed_file("../tls/testdata/server_p256.der")) catch |err| { l.close(fs); return err; };
    const list = [1]tls.x509.Certificate{root};
    const roots = tls.x509.Roots{ .certs = &list };
    var plain = Client{ .io = fs, .a };
    var qb: [64]u8 = undefined;
    const quit = fmt.buf_print(&qb, $"https://localhost:{port}/quit") catch |err| { l.close(fs); return err; };
    const release: Fn() void = || => {
        if (plain.fetch(quit, .{ .roots = &roots })) |r| r.deinit() else |_| {}
    };
    var pool = Pool.init(a);
    const failed_with: ?anyerror = finish_value: {
        var c = Client{ .io = fs, .a, .pool = &pool };
        var ub: [64]u8 = undefined;
        const url = fmt.buf_print(&ub, $"https://localhost:{port}/hello") catch |err| break :finish_value err;
        for (0..2) |_| {
            const r = c.fetch(url, .{ .roots = &roots }) catch |err| break :finish_value err;
            #expect(r.head.status == 200) catch |err| { r.deinit(); break :finish_value err; };
            const body = r.read_all(a, 1024) catch |err| { r.deinit(); break :finish_value err; };
            #expect(body == "secure hello") catch |err| { mem.free(a, body); r.deinit(); break :finish_value err; };
            mem.free(a, body);
            r.deinit();
        }
        #expect(pool.idle_count() == 1) catch |err| break :finish_value err;
        // 测试的服务器一次只服务一个连接：先把池里空着的关掉
        pool.deinit();
        pool = Pool.init(a);
        // 不信任的根：握不了手
        const no_roots = tls.x509.Roots{ .certs = &.{} };
        var other = Client{ .io = fs, .a };
        #expect(if (other.fetch(url, .{ .roots = &no_roots })) |r| blk: {
            r.deinit();
            break :blk false;
        } else |e| e == error.tls_failed) catch |err| break :finish_value err;
        break :finish_value null;
    };
    pool.deinit();
    release(); t.join();
    l.close(fs);
    if (failed_with) |failure_value| return failure_value;
}

test "http 客户端：URL 的各种写法" {
    const u = parse_url("http://user@[::1]:8080/a/b?x=1#frag") catch |err| return err;
    #expect(u.host == "::1" and u.ipv6 and u.port == 8080 and u.target == "/a/b?x=1") catch |err| return err;
    const v = parse_url("HTTPS://example.com?q") catch |err| return err;
    #expect(v.port == 443 and v.target == "?q" and v.host == "example.com") catch |err| return err;
    const w = parse_url("http://h") catch |err| return err;
    #expect(w.port == 80 and w.target == "/") catch |err| return err;
    #expect(if (parse_url("example.com/x")) |_| false else |_| true) catch |err| return err;
    #expect(if (parse_url("http://h:99999/")) |_| false else |_| true) catch |err| return err;
    var buf: [2048]u8 = undefined;
    #expect((resolve(&buf, parse_url("http://h:8/a/b/c?q") catch |err| return err, "d") catch |err| return err) == "http://h:8/a/b/d") catch |err| return err;
    #expect((resolve(&buf, parse_url("http://h/a/b") catch |err| return err, "/x") catch |err| return err) == "http://h:80/x") catch |err| return err;
    #expect((resolve(&buf, parse_url("http://h/") catch |err| return err, "http://o/y") catch |err| return err) == "http://o/y") catch |err| return err;
}

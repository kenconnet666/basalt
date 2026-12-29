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
import std.core.json;
import std.core.time;
import std.core.text;
import std.thread.sync;
import std.core.collections.{List, RawList};
import std.compress;
import std.tls;
import std.crypto;
import std.core.base64;
import .websocket.{WebSocket, accept_key};
import .head.{Head, Header, Method, parse_response, check_header, method_name};
import .body.{Input, BodyReader, Framing};

pub const Url = struct {
    scheme: []const u8, // 小写以前的原样（比较时不分大小写）
    host: []const u8, // IPv6 不带方括号
    port: u16,
    target: []const u8, // 路径和查询（没写是 "/"），不含 #片段
    ipv6: bool = false,
};

// scheme://[用户@]主机[:端口][/路径][?查询][#片段]；端口默认 http 80、https 443
pub fn parse_url(s: []const u8) !Url {
    const sep = s.index_of("://") ?? return error.bad_url;
    const scheme = s[0..sep];
    if (scheme.len == 0) return error.bad_url;
    var rest = s[sep + 3 ..];
    if (rest.index_of_byte('#')) |h| rest = rest[0..h];
    const path_at = index_of_any(rest, "/?") ?? rest.len;
    var authority = rest[0..path_at];
    var target = rest[path_at..];
    if (target.len == 0) target = "/";
    if (authority.index_of_byte('@')) |at| authority = authority[at + 1 ..];
    var url = Url{ .scheme, .host = authority, .port = 0, .target };
    var port_text: []const u8 = "";
    if (authority.len > 0 and authority[0] == '[') {
        const close = authority.index_of_byte(']') ?? return error.bad_url;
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
        for c in port_text {
            if (c < '0' or c > '9') return error.bad_url;
            p = p * 10 + (c - '0');
            if (p > 65535) return error.bad_url;
        }
        url.port = p as u16;
    } else {
        url.port = if (text.ascii.eql_ignore_case(scheme, "https") or text.ascii.eql_ignore_case(scheme, "wss")) 443
            else 80;
    }
    return url;
}

fn index_of_any(s: []const u8, chars: []const u8) ?usize {
    for c, i in s, [0..) {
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
    // 从开始连到正文读完一共最多多久（跟着重定向走的也算在里面）：到了是 error.timed_out。不给就一直等——对面收了请求不回话时会卡住，
    // 对外的服务都该给。查域名那一步照系统的（它自己几秒到十几秒）
    timeout: ?time.Duration = null,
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
    @also_called("request", "post", "put", "patch", "delete", "head", "do", "execute")
    pub fn fetch(self: *const Client, url_text: []const u8, opts: FetchOptions = .{}) !*Response {
        var url = try parse_url(url_text);
        var method = opts.method;
        var send_body = opts.body;
        var redirects: u8 = 0;
        const end = until(opts.timeout);
        // 重定向的目标拼在这里（Location 可能是相对的）
        var location: [2048]u8 = undefined;
        while (true) {
            const resp = try self.send(url, method, send_body, opts, end);
            const status = resp.head.status;
            const redirect = status == 301 or status == 302 or status == 303 or status == 307 or status == 308;
            const loc = resp.head.get("location");
            if (!redirect or loc == null or opts.max_redirects == 0) return resp;
            if (redirects == opts.max_redirects) {
                resp.deinit();
                return error.too_many_redirects;
            }
            redirects += 1;
            const next = resolve(&location, url, loc) catch |e| {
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
    pub fn websocket(self: *const Client, url_text: []const u8, opts: FetchOptions) !WebSocket {
        var url = try parse_url(url_text);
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
        const resp = try self.send(url, .get, null, o, until(o.timeout)); // 限的是握手：之后一条消息等多久都行
        errdefer resp.deinit();
        resp.conn.deadline = null;
        var acc: [28]u8 = undefined;
        const want = accept_key(&acc, key);
        const ok = resp.head.status == 101 and resp.head.has_token("upgrade", "websocket") and
            resp.head.has_token("connection", "upgrade") and (resp.head.get("sec-websocket-accept") ?? "") == want;
        if (!ok) {
            return error.websocket_handshake;
        }
        resp.body = BodyReader.init(&resp.input, .until_close, 0);
        const w = if (resp.tls) |*t| t.writer() else resp.conn.writer();
        return .{
            .a = self.a,
            .r = resp.body.reader(),
            .w,
            .client = true,
            .fs = self.io,
            .on_deinit = .{ .ctx = resp, .f = release_response }
        };
    }

    // GET 一个 URL，正文整个读进来（超过 limit 是 body_too_large）；状态码不看（要看的用 fetch）
    @also_called("download", "get_text")
    pub fn get(self: *const Client, url: []const u8, limit: usize) ![]u8 {
        const resp = try self.fetch(url, .{});
        defer resp.deinit();
        return resp.read_all(self.a, limit);
    }

    fn send(
        self: *const Client, url: Url, method: Method, body: ?[]const u8, opts: FetchOptions, end: ?time.Instant
    ) !*Response {
        const https = text.ascii.eql_ignore_case(url.scheme, "https");
        if (!https and !text.ascii.eql_ignore_case(url.scheme, "http")) return error.unsupported_scheme;
        for h in opts.headers { (try check_header(h)); }
        const upgrade = opts.websocket_key.len > 0;
        // 先用池里的连接；对面在空闲时关了（写不出去、一个字节都没回）就换一个新连的再发一次
        if (self.pool) |pool| {
            if (!upgrade) {
                if (pool.take(https, url.host, url.port)) |resp| {
                    resp.conn.deadline = end;
                    if (self.exchange(resp, url, https, method, body, opts)) |_| return resp else |e| {
                        const why = resp.reason(e);
                        const stale = resp.stale;
                        resp.pool = null;
                        resp.deinit();
                        if (!stale or why == error.timed_out) return why;
                    }
                }
            }
        }
        const resp = try self.connect(url, https, opts, end);
        errdefer {
            resp.pool = null; // 没成：正文还没准备好，不能放回池里
            resp.deinit();
        }
        if (!upgrade) resp.pool = self.pool;
        self.exchange(resp, url, https, method, body, opts) catch |e| return resp.reason(e);
        return resp;
    }

    // 新连一个（https 的握 TLS）
    fn connect(self: *const Client, url: Url, https: bool, opts: FetchOptions, end: ?time.Instant) !*Response {
        if (url.host.len > 255) return error.bad_url;
        const addrs = io.lookup(self.io, self.a, url.host, url.port) catch return error.connect_failed;
        defer mem.free(self.a, addrs);
        var sock: ?io.TcpStream = null;
        for addr in addrs {
            if (end) |t| {
                const now = time.Instant.now();
                if (now >= t) return error.timed_out;
                sock = io.TcpStream.connect_within(self.io, addr, t.since(now)) catch |e| {
                    if (e == error.timed_out) return e;
                    continue;
                };
            } else sock = io.TcpStream.connect(self.io, addr) catch continue;
            break;
        }
        const s = sock ?? return error.connect_failed;
        const resp = mem.create(self.a, Response);
        const buf = mem.alloc(self.a, u8, opts.max_head);
        resp.* = .{
            .a = self.a,
            .conn = io.stream(s, self.io),
            .input = undefined,
            .body = undefined,
            .https,
            .port = url.port
        };
        resp.input = .{ .r = resp.conn.reader(), .buf };
        resp.conn.deadline = end;
        errdefer resp.deinit();
        mem.copy(resp.host_buf[0..url.host.len], url.host);
        resp.host_len = url.host.len;
        if (https) {
            // 系统的根证书只在握手时要：握完就放（给了 roots 就用给的）
            var store = tls.RootStore.init(self.a);
            defer store.deinit();
            var sys_roots: tls.x509.Roots = undefined;
            if (opts.roots == null) {
                store = tls.RootStore.system(self.a) catch return error.tls_failed;
                sys_roots = store.roots();
            }
            const roots = opts.roots ?? &sys_roots;
            resp.tls = tls.Conn.connect(self.a, resp.conn.reader(), resp.conn.writer(), .{
                .host = url.host,
                .roots,
                .alpn = &.{"http/1.1"},
                .diagnostics = opts.tls_diagnostics
            }) catch return resp.reason(error.tls_failed);
            resp.input.r = resp.tls.reader();
        }
        return resp;
    }

    // 在一个连接上发请求、读响应头、按分帧准备好正文。连接是从池里拿的、对面已经关了时 resp.stale 是真
    fn exchange(
        self: *const Client, resp: *Response, url: Url, https: bool, method: Method, body: ?[]const u8,
        opts: FetchOptions
    ) !void {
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
            w.print($"\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {opts.websocket_key}\r\n")
                catch return error.bad_url;
        } else {
            // 有池时连接留着（HTTP/1.1 默认就是），没有时说关
            w.write(if (resp.pool != null) "\r\n" else "\r\nConnection: close\r\n") catch return error.bad_url;
            if (opts.decompress and !has(opts.headers, "accept-encoding"))
                w.write("Accept-Encoding: gzip, deflate, zstd\r\n") catch return error.bad_url;
        }
        if (body != null) w.print($"Content-Length: {body.len}\r\n") catch return error.bad_url;
        const cw = if (resp.tls) |*t| t.writer() else resp.conn.writer();
        resp.stale = true; // 写失败、一个字节都没回之前算对面关了
        cw.write(hw.written()) catch return error.write_failed;
        for h in opts.headers { cw.print($"{h.name}: {h.value}\r\n") catch return error.write_failed; }
        cw.write("\r\n") catch return error.write_failed;
        if (body != null) cw.write(body) catch return error.write_failed;
        cw.flush() catch return error.write_failed;
        // 响应头（1xx 的跳过）
        while (true) {
            const head_text = (try resp.input.read_head()) ?? return error.truncated;
            resp.stale = false;
            try parse_response(head_text, &resp.head);
            if (resp.head.status >= 200 or (upgrade and resp.head.status == 101)) break;
        }
        const st = resp.head.status;
        const framing: Framing = if (method == .head or st == 204 or st == 304) .none
            else if (resp.head.chunked) .chunked
            else if (resp.head.content_length != null) .length
            else .until_close;
        resp.body = BodyReader.init(&resp.input, framing, resp.head.content_length ?? 0);
        if (opts.decompress and framing != .none) {
            switch (resp.head.encoding) {
                .gzip, .deflate => {
                    const d = compress.Decompressor.init(
                        self.a, resp.body.reader(), if (resp.head.encoding == .gzip) .gzip else .zlib
                    );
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
    idle: RawList(*Response) = .{},
    max_idle: usize = 16,

    pub fn init(a: mem.Allocator) Pool {
        return .{ .a };
    }

    // 关掉所有空闲的连接
    pub fn deinit(self: *Pool) void {
        for r in self.idle.items {
            r.pool = null;
            r.deinit();
        }
        self.idle.deinit(self.a);
    }

    // 现在空着的连接数
    pub fn idle_count(self: *Pool) usize {
        var g = self.mu.lock();
        defer g.deinit();
        return self.idle.items.len;
    }

    fn take(self: *Pool, https: bool, host: []const u8, port: u16) ?*Response {
        var g = self.mu.lock();
        defer g.deinit();
        var i = self.idle.items.len;
        while (i > 0) {
            i -= 1;
            const r = self.idle.items[i];
            if (r.https == https and r.port == port and text.ascii.eql_ignore_case(r.host_buf[0..r.host_len], host)) {
                self.idle.remove(i);
                return r;
            }
        }
        return null;
    }

    fn put(self: *Pool, r: *Response) bool {
        var g = self.mu.lock();
        defer g.deinit();
        if (self.idle.items.len >= self.max_idle) return false;
        r.conn.deadline = null; // 限时是那一个请求的
        self.idle.push(self.a, r);
        return true;
    }
};

fn until(d: ?time.Duration) ?time.Instant {
    return time.Instant.now() + (d ?? return null);
}

fn release_response(p: *anyopaque) void {
    (p as *Response).deinit();
}

fn has(headers: []const Header, name: []const u8) bool {
    for h in headers {
        if (text.ascii.eql_ignore_case(h.name, name)) return true;
    }
    return false;
}

// 重定向的 Location 拼成完整的 URL：绝对的照用，/ 开头的换掉路径，别的接在当前路径的目录后面
fn resolve(buf: *[2048]u8, base: Url, loc: []const u8) ![]const u8 {
    if (loc.index_of("://") != null) return loc;
    var w = io.FixedWriter.init(buf);
    const ww = w.writer();
    const ipv6_open = if (base.ipv6) "[" else "";
    const ipv6_close = if (base.ipv6) "]" else "";
    ww.print($"{base.scheme}://{ipv6_open}{base.host}{ipv6_close}:{base.port}") catch return error.bad_url;
    if (loc.len > 0 and loc[0] == '/') {
        ww.write(loc) catch return error.bad_url;
    } else {
        const path = base.target[0 .. index_of_any(base.target, "?") ?? base.target.len];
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

    // 读写不成是因为到时间了：报 timed_out
    fn reason(self: *const Response, e: anyerror) anyerror {
        return if (self.conn.failure == error.timed_out) error.timed_out else e;
    }

    // 正文（gzip / deflate / zstd 的已经解开）。读的时候到了 timeout 也是 read_failed（conn.failure 是 timed_out）；read_all 直接报 timed_out
    pub fn reader(self: *Response) io.Reader {
        if (self.decomp) |*d| return d.reader();
        return self.body.reader();
    }

    // 正文整个读进来（超过 limit 是 body_too_large）
    @also_called("text", "body", "content", "read_body")
    pub fn read_all(self: *Response, a: mem.Allocator, limit: usize) ![]u8 {
        if (self.decomp == null) return self.body.read_all(a, limit) catch |e| return self.reason(e);
        const d = self.decomp.reader();
        var list: RawList(u8) = .{};
        errdefer list.deinit(a);
        while (true) {
            list.ensure_capacity(a, list.items.len + 16384);
            const n = d.read(list.items.ptr[list.items.len..list.cap]) catch |e| {
                if (self.body.failure) |f| return self.reason(f); // 连接上的错（断了、到时间了、分块写错了）
                return if (e == error.out_of_memory) error.out_of_memory else error.bad_encoding;
            };
            if (n == 0) break;
            list.items = list.items.ptr[0 .. list.items.len + n];
            if (list.items.len > limit) return error.body_too_large;
        }
        return list.to_owned_slice(a);
    }

    /// 正文当 JSON 读成 T（字从 a 分配）
    @also_called("body_json", "get_json", "decode_json")
    pub fn read_json(self: *Response, T: type, a: mem.Allocator, limit: usize) !T {
        const body = try self.read_all(a, limit);
        defer mem.free(a, body);
        return json.parse(T, a, body);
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
        var srv = Server.init(a, conn.reader(), conn.writer(), .{});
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
const hello_zst = [_]u8{
    0x28, 0xb5, 0x2f, 0xfd, 0x20, 0x1f, 0x8d, 0x00, 0x00, 0x58, 0x7a, 0x73, 0x74, 0x64, 0x20, 0x62, 0x6f, 0x64, 0x79,
    0x2c, 0x20, 0x01, 0x00, 0xa6, 0x8b, 0x17
};

fn route(a: mem.Allocator, req: *Request) !void {
    const t = req.head.target;
    if (t == "/hello") return req.respond(200, &.{.{ .name = "Content-Type", .value = "text/plain" }}, "hello");
    if (t == "/gzip") {
        const z = try compress.compress(a, "zipped body, zipped body, zipped body", .{ .container = .gzip });
        defer mem.free(a, z);
        return req.respond(200, &.{.{ .name = "Content-Encoding", .value = "gzip" }}, z);
    }
    if (t == "/zstd") return req.respond(200, &.{.{ .name = "Content-Encoding", .value = "zstd" }}, &hello_zst);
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

test "http 客户端：经本机的 TCP 连自己的服务器——取正文、gzip / zstd 自动解开、POST 回显、跟着重定向走、分块、404、重定向转圈报错" {
    const a = testing.allocator();
    const fs = io.blocking();
    const l = try io.TcpListener.listen(fs, io.Address.localhost(0));
    defer l.close(fs);
    const port = try l.port();
    var quit_url: [64]u8 = undefined;
    const quit = try fmt.buf_print(&quit_url, $"http://127.0.0.1:{port}/quit");
    var t = try thread.spawn(a, .{}, test_server, .{l});
    var c = Client{ .io = fs, .a };
    defer { // 让服务器线程收到 /quit 退出，再等它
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
    const unzstd = try c.get(try fmt.buf_print(&ub, $"http://localhost:{port}/zstd"), 1024);
    defer mem.free(a, unzstd);
    try #expect(unzstd == "zstd body, zstd body, zstd body");
    const echo = try c.fetch(try fmt.buf_print(&ub, $"http://127.0.0.1:{port}/echo"), .{
        .method = .post,
        .body = "posted data"
    });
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
    if (c.fetch(try fmt.buf_print(&ub, $"http://127.0.0.1:{port}/dir/loop"), .{ .max_redirects = 2 })) |r| {
        r.deinit();
        return error.test_failed;
    } else |e| try #expect(e == error.too_many_redirects);
}

test "WebSocket：经本机的 TCP 连自己的服务器——文字、100 KB 的二进制（64 位的长度）、ping、关闭握手；不是升级的请求回 400" {
    const a = testing.allocator();
    const fs = io.blocking();
    const l = try io.TcpListener.listen(fs, io.Address.localhost(0));
    defer l.close(fs);
    const port = try l.port();
    var quit_url: [64]u8 = undefined;
    const quit = try fmt.buf_print(&quit_url, $"http://127.0.0.1:{port}/quit");
    var t = try thread.spawn(a, .{}, test_server, .{l});
    var c = Client{ .io = fs, .a };
    defer {
        if (c.fetch(quit, .{})) |r| r.deinit() else |_| {}
        t.join();
    }
    var ub: [64]u8 = undefined;
    var ws = try c.websocket(try fmt.buf_print(&ub, $"ws://127.0.0.1:{port}/ws"), .{});
    defer ws.deinit();
    try ws.send_text("hello websocket");
    const m1 = (try ws.receive()).!;
    defer m1.deinit(a);
    try #expect(m1.kind == .text and m1.data == "hello websocket");
    var big = List(u8).init(a);
    defer big.deinit();
    for i in [0..100000) { (big.push(#trunc(u8, i * 13))); }
    try ws.ping("are you there");
    try ws.send_binary(big.items);
    const m2 = (try ws.receive()).!; // 对面的 pong 跳过了
    defer m2.deinit(a);
    try #expect(m2.kind == .binary and m2.data == big.items);
    try ws.close(1000, "bye");
    try #expect((try ws.receive()) == null and ws.close_code.! == 1000);
    const plain = try c.fetch(try fmt.buf_print(&ub, $"http://127.0.0.1:{port}/ws"), .{});
    defer plain.deinit();
    try #expect(plain.head.status == 400);
}

test "http 客户端：连接池复用 keep-alive 的连接，没读完的正文读掉再放回去；不给池是一个请求一个连接" {
    const a = testing.allocator();
    const fs = io.blocking();
    const l = try io.TcpListener.listen(fs, io.Address.localhost(0));
    defer l.close(fs);
    const port = try l.port();
    var quit_url: [64]u8 = undefined;
    const quit = try fmt.buf_print(&quit_url, $"http://127.0.0.1:{port}/quit");
    var t = try thread.spawn(a, .{}, test_server, .{l});
    var plain = Client{ .io = fs, .a };
    defer {
        if (plain.fetch(quit, .{})) |r| r.deinit() else |_| {}
        t.join();
    }
    // 测试的服务器一次只服务一个连接：池里空着的连接要先关掉，退出的请求才连得上
    var pool = Pool.init(a);
    defer pool.deinit();
    var c = Client{ .io = fs, .a, .pool = &pool };
    var ub: [64]u8 = undefined;
    const id_url = try fmt.buf_print(&ub, $"http://127.0.0.1:{port}/id");
    const id1 = try c.get(id_url, 64);
    defer mem.free(a, id1);
    try #expect(pool.idle_count() == 1);
    const id2 = try c.get(id_url, 64);
    defer mem.free(a, id2);
    try #expect(id1 == id2); // 同一个连接
    var hb: [64]u8 = undefined;
    const r = try c.fetch(try fmt.buf_print(&hb, $"http://127.0.0.1:{port}/hello"), .{});
    r.deinit(); // 正文没读：替它读掉、放回去
    const id3 = try c.get(id_url, 64);
    defer mem.free(a, id3);
    try #expect(id3 == id1);
    pool.deinit();
    pool = Pool.init(a);
    const id4 = try plain.get(id_url, 64); // 不给池：新连一个、用完关掉
    defer mem.free(a, id4);
    try #expect(!(id4 == id1));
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
        if (tls.Conn.accept(a, conn.reader(), conn.writer(), .{
            .cert_chain = &chain,
            .key,
            .alpn = &.{"http/1.1"}
        })) |t| {
            var tc = t;
            var srv = Server.init(a, tc.reader(), tc.writer(), .{});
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
    const l = try io.TcpListener.listen(fs, io.Address.localhost(0));
    defer l.close(fs);
    const port = try l.port();
    var t = try thread.spawn(a, .{}, tls_server, .{l});
    const root = try tls.x509.Certificate.parse(#embed_file("../tls/testdata/server_p256.der"));
    const list = [1]tls.x509.Certificate{root};
    const roots = tls.x509.Roots{ .certs = &list };
    var plain = Client{ .io = fs, .a };
    var qb: [64]u8 = undefined;
    const quit = try fmt.buf_print(&qb, $"https://localhost:{port}/quit");
    defer {
        if (plain.fetch(quit, .{ .roots = &roots })) |r| r.deinit() else |_| {} // 叫测试的服务器退出
        t.join();
    }
    var pool = Pool.init(a);
    defer pool.deinit();
    var c = Client{ .io = fs, .a, .pool = &pool };
    var ub: [64]u8 = undefined;
    const url = try fmt.buf_print(&ub, $"https://localhost:{port}/hello");
    for _ in [0..2) {
        const r = try c.fetch(url, .{ .roots = &roots });
        defer r.deinit();
        try #expect(r.head.status == 200);
        const body = try r.read_all(a, 1024);
        defer mem.free(a, body);
        try #expect(body == "secure hello");
    }
    try #expect(pool.idle_count() == 1);
    // 测试的服务器一次只服务一个连接：先把池里空着的关掉
    pool.deinit();
    pool = Pool.init(a);
    // 不信任的根：握不了手
    const no_roots = tls.x509.Roots{ .certs = &.{} };
    var other = Client{ .io = fs, .a };
    if (other.fetch(url, .{ .roots = &no_roots })) |r| {
        r.deinit();
        return error.test_failed;
    } else |e| try #expect(e == error.tls_failed);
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

// 收了请求以后：/mute 一个字不回，/half 回了头和一半正文就不动了；等到那头关了为止
test fn stalling(fs: io.Io, l: io.TcpListener) void {
    const s = l.accept(fs) catch return;
    defer s.close(fs);
    var buf: [2048]u8 = undefined;
    const n = s.read(fs, &buf) catch return;
    if (buf[0..n].starts_with("GET /half "))
        s.write_all(fs, "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nhello") catch {};
    while ((s.read(fs, &buf) catch 0) != 0) {}
}

test fn mute(fs: io.Io, a: mem.Allocator) !void {
    const l = try io.TcpListener.listen(fs, io.Address.localhost(0));
    defer l.close(fs);
    var g = io.Group.init(fs, a);
    defer g.wait();
    // 忙的机器上连接都没连上就到时了，那一个还等在 accept 上：去连一下放它走（不然 g.wait 等到天亮，CI 上踩过）
    defer { if (io.TcpStream.connect(fs, io.Address.localhost(l.port() catch 0))) |s| s.close(fs) else |_| {} }
    const c = Client{ .io = fs, .a };
    var buf: [64]u8 = undefined;
    try g.spawn(stalling, .{ fs, l });
    const url = try fmt.buf_print(&buf, $"http://127.0.0.1:{try l.port()}/mute");
    try #expect_error(error.timed_out, c.fetch(url, .{ .timeout = .from_ms(60) }));
}

// 时间要对的在模拟的网络里测：机器再慢也一毫秒不差（在真的网上，头要在限时里回来，CI 上 60、400 毫秒都不够过）
test fn half_way(fs: io.Io, a: mem.Allocator) !void {
    const l = try io.TcpListener.listen(fs, io.Address.localhost(80));
    defer l.close(fs);
    var g = io.Group.init(fs, a);
    defer g.wait();
    try g.spawn(stalling, .{ fs, l });
    var pool = Pool.init(a);
    defer pool.deinit();
    const c = Client{ .io = fs, .a, .pool = &pool };
    const start = time.Instant.now();
    const r = try c.fetch("http://localhost/half", .{ .timeout = .from_ms(400) });
    defer r.deinit();
    try #expect(r.head.status == 200 and start.elapsed().ms() < 10);
    try #expect_error(error.timed_out, r.read_all(a, 100));
    try #expect(start.elapsed().ms() == 400 and pool.idle_count() == 0);
}

test "timeout：不回话的、回到一半不动的都报 timed_out（阻塞版、事件版、模拟的网）" {
    const a = testing.allocator();
    try mute(io.blocking(), a);
    var ev = try io.Evented.init(a, .{});
    defer ev.deinit();
    try ev.run(mute, .{ ev.io(), a });
    var sim = io.SimIo.init(a, .{});
    defer sim.deinit();
    try sim.run(mute, .{ sim.io(), a });
    try sim.run(half_way, .{ sim.io(), a });
}

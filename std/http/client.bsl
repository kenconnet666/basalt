//*
HTTP/1.1 客户端：解析 URL、查地址、连上、发请求、读响应头；正文边读边给（自己是 io.Reader），gzip / deflate / zstd 的自动解开（std.compress）。
跟着 301 / 302 / 303 / 307 / 308 走（303、以及 301 / 302 的 POST 之后改成不带正文的 GET，同浏览器和 curl），最多 max_redirects 次。

    const c = http.Client.init(a);
    const page = try c.get("http://example.com/", 1 << 20);

    const resp = try c.fetch("http://example.com/up", .{ .method = .post, .body = data });
    // 用完后调用 resp.deinit()，提前返回也要释放。
    const res = try c.send_json("http://example.com/notes", .{ .text = "hi" });       // 写成 JSON 发，头也写好
    const res = try c.send_form(url, .{ .title = "猫", .photo = http.DiskFile{ .path = "cat.png" } });   // 表单、传文件
    if (!resp.ok()) …                                          // 状态码不是 200～299；具体是几看 resp.status()
    const n = try resp.reader().read(&buf);

https 的经 std.tls（TLS 1.3，系统的根证书）。Client 给了 pool 就复用连接（keep-alive），不给是一个请求一个连接（发 Connection: close）。
*//

import std.io;
import std.core.mem;
import std.core.json;
import std.core.time;
import std.core.fmt;
import std.core.text;
import std.core.text.charset;
import std.thread.sync;
import std.core.collections.{List, RawList};
import std.compress;
import std.tls;
import std.crypto;
import std.core.base64;
import .websocket.{WebSocket, accept_key};
import .send.{Form};
import .jar.{Jar};
import .head.{Head, Header, Method, parse_response, check_header, method_name, reason as status_reason};
import .events.{EventReader};
import .body.{Input, BodyReader, BodyWriter, Framing};
import .forms.{param_of};

pub const Url = struct {
    scheme: []const u8, // 小写以前的原样（比较时不分大小写）
    host: []const u8, // IPv6 不带方括号
    port: u16,
    target: []const u8, // 路径和查询（没写是 "/"），不含 #片段
    ipv6: bool = false,
};

// 写进请求行的路径和查询：空格、中文这些写成 %XX（同浏览器），已经写好的 %20 不动
const Target = struct {
    s: []const u8,

    pub fn format(self: Target, w: io.Writer) !void {
        var from: usize = 0;
        for c, i in self.s, [0..) {
            if (c > ' ' and c < 0x7f and c not in .{ '"', '<', '>', '`', '{', '}', '|', '\\', '^' }) continue;
            try w.print($"{self.s[from..i]}%{c:02X}");
            from = i + 1;
        }
        try w.write(self.s[from..]);
    }
};

// scheme://[用户@]主机[:端口][/路径][?查询][#片段]；端口默认 http 80、https 443
// 夹着换行这类控制字符的是 bad_url：写进请求行会变成别的请求头（拿别人给的字拼网址时就是漏洞）
pub fn parse_url(s: []const u8) !Url {
    for c in s { if (c < ' ' or c == 0x7f) return error.bad_url; }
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
    if (url.host.len == 0 or url.host.contains(" ")) return error.bad_url;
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

/// 网址是 base 的那一页上写着的 to 指到哪（RFC 3986 第 5 节）：接在同一个目录后面的 "b.html"、"../b"，换掉整条路径的 "/b"，
/// 换主机的 "//cdn/x"，只换查询的 "?page=2"；本来就完整的（"https://…"、"mailto:…"）照原样。前后的空白不算，#片段留着。base 不是网址：error.bad_url
///     const next = try http.join_url(a, resp.url, "../list?page=2");
@also_called("urljoin", "url_join", "resolve_url", "resolve_reference", "absolute_url", "relative_url")
pub fn join_url(a: mem.Allocator, base: []const u8, to: []const u8) ![]u8 {
    const link = to.trim();
    if (scheme_of(link) != null) return mem.dupe(a, u8, link);
    const scheme = scheme_of(base) ?? return error.bad_url;
    const page = base[scheme.len + 1 ..].before("#"); // //主机/路径?查询
    if (!page.starts_with("//")) return error.bad_url;
    if (link.starts_with("//")) return fmt.alloc_print(a, $"{scheme}:{link}");
    const root = 2 + (index_of_any(page[2..], "/?") ?? page.len - 2);
    const path = page[root..].before("?");
    const own = link[0 .. index_of_any(link, "?#") ?? link.len]; // to 自己写的路径
    const tail = link[own.len..];
    var out = List(u8).init(a);
    errdefer out.deinit();
    out.print($"{scheme}:{page[0..root]}");
    if (own.len == 0) {
        out.append_slice(if (path.len == 0) "/" else path);
        if (!tail.starts_with("?")) out.append_slice(page[root + path.len ..]);
    } else if (own[0] == '/') {
        add_path(&out, own);
    } else {
        const whole = fmt.alloc_print(a, $"{path.before_last("/")}/{own}");
        defer mem.free(a, whole);
        add_path(&out, whole);
    }
    out.append_slice(tail);
    return out.to_owned_slice();
}

// "https://…" 的 https、"mailto:x" 的 mailto；相对的是 null（冒号前面有 / ? # 的不是协议）
fn scheme_of(s: []const u8) ?[]const u8 {
    const end = s.index_of_byte(':') ?? return null;
    if (end == 0 or !text.ascii.is_alpha(s[0])) return null;
    for c in s[0..end] { if (!text.ascii.is_alnum(c) and c != '+' and c != '-' and c != '.') return null; }
    return s[0..end];
}

// / 开头的路径接到 out 后面，. 和 .. 走掉（多出来的 .. 停在根上）
fn add_path(out: *List(u8), path: []const u8) void {
    const start = out.items.len;
    var rest = path[1..];
    while (true) {
        const end = rest.index_of_byte('/');
        const part = rest[0 .. end ?? rest.len];
        if (part == "..") out.truncate(start + (out.items[start..].last_index_of("/") ?? 0));
        if (part != "." and part != "..") {
            out.push('/');
            out.append_slice(part);
        } else if (end == null) out.push('/');
        rest = rest[(end ?? break) + 1 ..];
    }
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
    @also_called("data", "payload", "content") body: ?[]const u8 = null,
    /// 正文边读边发，不攒在内存里：上传大文件（.body_from = file.reader()）、转发收到的请求（req.reader()）。写了它就不看 body。
    /// 读过的流没有第二遍：每次都新开一个连接；对面用 307 / 308 让换个地方再发一遍时，那个回应原样交回来
    @also_called("body_reader", "body_stream", "upload", "stream") body_from: ?io.Reader = null,
    /// body_from 一共多少字节：写了发 Content-Length，不写分块发（很老的服务不认分块）
    @also_called("content_length", "body_len") body_length: ?u64 = null,
    decompress: bool = true, // 发 Accept-Encoding: gzip, deflate, zstd，回来的自动解开
    @also_called("follow_redirects", "redirects", "redirect") max_redirects: u8 = 5,
    // 从开始连到正文读完一共最多多久（跟着重定向走的也算在里面）：到了是 error.timed_out。不给就一直等——对面收了请求不回话时会卡住，
    // 对外的服务都该给。查域名那一步照系统的（它自己几秒到十几秒）
    @also_called("time_limit", "deadline", "timeout_ms") timeout: ?time.Duration = null,
    max_head: usize = 16 * 1024,
    tls_diagnostics: ?*tls.Diagnostics = null, // HTTPS 握手失败（tls_failed）时具体的原因
    roots: ?*const tls.x509.Roots = null, // HTTPS 信任的根证书（不给是系统的；自己的 CA、测试用）
    websocket_key: []const u8 = "", // 内部用：Client.websocket 的握手（发升级的头、停在 101）
};

// 请求的正文：没有、现成的一段、边读边发的
const Payload = union(enum) { none, bytes: []const u8, stream: struct { r: io.Reader, len: ?u64 } };

pub const Client = struct {
    io: io.Io,
    a: mem.Allocator,
    pool: ?*Pool = null, // 给了就复用连接（keep-alive）；不给是一个请求一个连接
    jar: ?*Jar = null, // 给了就记 cookie：回来的收下、后面的请求带上（jar.bsl），重定向的每一跳也是
    /// send_json、read_json 的 JSON 怎么写：c.json_options = .{ .case = .camel, .omit_null = true }（键是 userId，没给的字段不发）
    @also_called("json_style", "json_opts") json_options: json.Options = .{},

    /// 用这里当前的 Io（io.current()）：在事件循环的协程里建的，等回应时让出给别的协程；别处就是等着。
    /// 循环里建、交给别的线程用的写 Client{ .io = io.blocking(), .a }
    @also_called("new", "create")
    pub fn init(a: mem.Allocator) Client { return .{ .io = io.current(), .a }; }

    // 发一个请求，返回响应（头读完了，正文还在连接上）；用完 deinit
    @also_called("request", "post", "put", "patch", "delete", "head", "do", "execute")
    pub fn fetch(self: *const Client, url_text: []const u8, opts: FetchOptions = .{}) !*Response {
        var arena = mem.Arena.init(self.a); // 跟着重定向走时拼的网址、挑剩下的头；不重定向就什么都不要
        defer arena.deinit();
        var here = url_text;
        var o = opts;
        var send_body: Payload = if (opts.body_from) |r| .{ .stream = .{ .r, .len = opts.body_length } }
            else if (opts.body) |b| .{ .bytes = b } else .none;
        var redirects: u8 = 0;
        const end = until(opts.timeout);
        while (true) {
            const url = try parse_url(here);
            const resp = try self.send(url, o.method, send_body, self.with_cookies(arena.allocator(), url, o), end);
            if (self.jar) |j| j.take(url, resp.head.headers());
            resp.url = mem.dupe(resp.a, u8, here);
            resp.json_options = self.json_options;
            const status = resp.head.status;
            const redirect = status == 301 or status == 302 or status == 303 or status == 307 or status == 308;
            const loc = resp.head.get("location");
            if (!redirect or loc == null or opts.max_redirects == 0) return resp;
            const drops = status == 303 or ((status == 301 or status == 302) and o.method == .post); // 改用 GET、不带正文
            if (!drops and send_body == .stream) return resp; // 要原样再发一遍，流已经读掉了
            defer resp.deinit();
            if (redirects == opts.max_redirects) return error.too_many_redirects;
            redirects += 1;
            here = try join_url(arena.allocator(), here, loc);
            const trusted = same_place(url, try parse_url(here));
            if (drops) {
                o.method = .get;
                send_body = .none;
            }
            if (drops or !trusted) o.headers = still_sent(arena.allocator(), o.headers, trusted, !drops);
        }
    }

    // 罐子里该带的 cookie 加进头里；自己写了 Cookie 头的不掺
    fn with_cookies(self: *const Client, @arena a: mem.Allocator, url: Url, opts: FetchOptions) FetchOptions {
        const j = self.jar ?? return opts;
        if (has(opts.headers, "cookie")) return opts;
        const value = j.header(a, url) ?? return opts;
        return .{ ..opts, .headers = [_][]const Header{ opts.headers, &.{.{ .name = "Cookie", .value }} }.concat(a) };
    }

    // 连上一个 WebSocket（ws:// 或者 wss://）：HTTP 的升级握手（RFC 6455 第 4.1 节），对面回 101 且 Sec-WebSocket-Accept 对得上
    pub fn websocket(self: *const Client, url_text: []const u8, opts: FetchOptions = .{}) !WebSocket {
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
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        o = self.with_cookies(arena.allocator(), url, o);
        const resp = try self.send(url, .get, .none, o, until(o.timeout)); // 限的是握手：之后一条消息等多久都行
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
            .conn = &resp.conn,
            .on_deinit = .{ .ctx = resp, .f = release_response }
        };
    }

    /// 把 value 写成 JSON 发过去（不写 method 是 POST）；回来的 JSON 用 res.read_json(T, a) 读。用完 deinit
    @also_called("post_json", "put_json", "json", "post")
    pub fn send_json(self: *const Client, url: []const u8, value: $T, opts: FetchOptions = .{}) !*Response {
        const body = try json.to_text(self.a, value, self.json_options);
        defer mem.free(self.a, body);
        var o = opts;
        o.body = body;
        return self.with_type(url, "application/json", o);
    }

    /// 发一张表单（不写 method 是 POST），字段照 fields 的名字：.{ .name = "小林", .photo = http.DiskFile{ .path = "cat.png" } }。
    /// 有文件的是 multipart/form-data，边读边发（send.bsl）。用完 deinit
    @also_called("post_form", "form", "upload", "post_file", "send_multipart", "submit")
    pub fn send_form(self: *const Client, url: []const u8, fields: $T, opts: FetchOptions = .{}) !*Response {
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        var form = try Form.init(self.io, arena.allocator(), fields);
        defer form.deinit();
        var o = opts;
        if (form.pieces.items.len == 1 and form.pieces.items[0] is .bytes b) o.body = b // 都在内存里：连接断了能重发
        else if (form.pieces.items.len == 0) o.body = "" else {
            o.body_from = form.reader();
            o.body_length = form.length;
        }
        return self.with_type(url, form.content_type, o);
    }

    fn with_type(self: *const Client, url: []const u8, kind: []const u8, opts: FetchOptions) !*Response {
        var o = opts;
        if (o.method == .get) o.method = .post;
        if (has(o.headers, "content-type")) return self.fetch(url, o);
        const headers = [_][]const Header{ o.headers, &.{.{ .name = "Content-Type", .value = kind }} }.concat(self.a);
        defer mem.free(self.a, headers);
        o.headers = headers;
        return self.fetch(url, o);
    }

    // GET 一个 URL，正文整个读进来（超过 limit 是 body_too_large）；状态码不看（要看的用 fetch）
    @also_called("download", "get_text")
    pub fn get(self: *const Client, url: []const u8, limit: usize = 16 << 20) ![]u8 {
        const resp = try self.fetch(url, .{});
        defer resp.deinit();
        return resp.read_all(self.a, limit);
    }

    fn send(
        self: *const Client, url: Url, method: Method, body: Payload, opts: FetchOptions, end: ?time.Instant
    ) !*Response {
        const https = text.ascii.eql_ignore_case(url.scheme, "https");
        if (!https and !text.ascii.eql_ignore_case(url.scheme, "http")) return error.unsupported_scheme;
        for h in opts.headers { (try check_header(h)); }
        const upgrade = opts.websocket_key.len > 0;
        // 先用池里的连接；对面在空闲时关了（写不出去、一个字节都没回）就换一个新连的再发一次。正文是流的没有第二次，直接新连
        if (self.pool) |pool| {
            if (!upgrade and body != .stream) {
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
        const now = time.Instant.now();
        const within: ?time.Duration = if (end) |t| .{ .ns = t.ns -| now.ns } else null;
        if (within) |d| if (d.ns == 0) return error.timed_out;
        const conn = io.connect(self.io, url.host, url.port, within)
            catch |e| return if (e in .{ error.timed_out, error.canceled }) e else error.connect_failed;
        // 用完要放回池里的从池自己的分配器要：self.a 可能只活这一次（处理函数里的 req.arena）
        const a = if (self.pool != null and opts.websocket_key.len == 0) self.pool.a else self.a;
        const resp = mem.create(a, Response);
        const buf = mem.alloc(a, u8, opts.max_head);
        resp.* = .{
            .a,
            .conn,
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
            resp.tls = tls.Conn.connect(a, resp.conn.reader(), resp.conn.writer(), .{
                .host = url.host,
                .roots,
                .alpn = &.{"http/1.1"},
                .diagnostics = opts.tls_diagnostics
            }) catch return resp.reason(error.tls_failed);
            resp.input.r = resp.tls.reader();
        }
        return resp;
    }

    fn send_request(
        w: *io.BufferedWriter, url: Url, https: bool, method: Method, body: Payload, opts: FetchOptions, keep: bool,
        unsent: *?anyerror
    ) !void {
        const host = if (url.ipv6) .{ "[", "]" } else .{ "", "" };
        try w.print($"{if (method == .other) "GET" else method_name(method)} {if (url.target[0] == '?') "/" else ""}{Target{ .s = url.target }} HTTP/1.1\r\nHost: {host.0}{url.host}{host.1}");
        if (url.port != (if (https) 443 else 80)) try w.print($":{url.port}");
        try w.write("\r\n");
        if (opts.websocket_key.len > 0) {
            try w.print($"Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {opts.websocket_key}\r\n");
        } else {
            if (!keep) try w.write("Connection: close\r\n"); // 有池时连接留着（HTTP/1.1 默认就是）
            if (opts.decompress and !has(opts.headers, "accept-encoding"))
                try w.write("Accept-Encoding: gzip, deflate, zstd\r\n");
        }
        const length: ?u64 = switch (body) { .none => null, .bytes => |b| b.len as u64, .stream => |s| s.len };
        if (length) |n| try w.print($"Content-Length: {n}\r\n") else if (body == .stream)
            try w.write("Transfer-Encoding: chunked\r\n");
        for h in opts.headers { try w.print($"{h.name}: {h.value}\r\n"); }
        try w.write("\r\n");
        switch (body) {
            .none => {},
            .bytes => |b| try w.write(b),
            .stream => |s| {
                var out = BodyWriter{
                    .w = w.writer(), .framing = if (s.len != null) .length else .chunked, .left = s.len ?? 0
                };
                try copy_body(s.r, &out, unsent);
            }
        }
        try w.flush();
    }

    // 流里的都发出去。不怪对面的错记在 unsent：读不出来的照它自己的错误，比说好的长度短是 truncated、长是 body_too_large
    fn copy_body(from: io.Reader, out: *BodyWriter, unsent: *?anyerror) !void {
        var buf: [16 * 1024]u8 = undefined;
        while (true) {
            const n = from.read(&buf) catch |e| {
                unsent.* = e;
                return e;
            };
            if (n == 0) break;
            if (out.framing == .length and n as u64 > out.left) {
                unsent.* = error.body_too_large;
                return error.body_too_large;
            }
            try out.write(buf[0..n]);
        }
        if (out.framing == .length and out.left != 0) {
            unsent.* = error.truncated;
            return error.truncated;
        }
        try out.finish();
    }

    // 在一个连接上发请求、读响应头、按分帧准备好正文。连接是从池里拿的、对面已经关了时 resp.stale 是真
    fn exchange(
        self: *const Client, resp: *Response, url: Url, https: bool, method: Method, body: Payload, opts: FetchOptions
    ) !void {
        resp.head = .{};
        resp.stale = true; // 写失败、一个字节都没回之前算对面关了
        // 攒成一次发：头、正文分开发就是几个包
        var buf: [8 * 1024]u8 = undefined;
        var held = io.BufferedWriter.init(if (resp.tls) |*t| t.writer() else resp.conn.writer(), &buf);
        var unsent: ?anyerror = null;
        var refused = false; // 正文没发完对面就不收了：多半已经回了为什么（413、401），读得到就交出去
        send_request(&held, url, https, method, body, opts, resp.pool != null, &unsent) catch {
            if (unsent) |e| return e;
            if (body != .stream) return error.write_failed;
            refused = true;
            resp.pool = null;
        };
        // 响应头（1xx 的跳过）
        while (true) {
            const head_text = (resp.input.read_head() catch |e| return if (refused) error.write_failed else e)
                ?? return if (refused) error.write_failed else error.truncated;
            resp.stale = false;
            try parse_response(head_text, &resp.head);
            if (resp.head.status >= 200 or (opts.websocket_key.len > 0 and resp.head.status == 101)) break;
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
                        resp.a, resp.body.reader(), if (resp.head.encoding == .gzip) .gzip else .zlib
                    );
                    resp.decomp = .{ .deflate = d };
                },
                .zstd => resp.decomp = .{ .zstd = compress.zstd.Decompressor.init(resp.a, resp.body.reader()) },
                else => {},
            }
        }
    }
};

/// 空闲的连接（keep-alive）：按（http / https、主机、端口）配；几个线程能同时用。连接用的内存从池的分配器要，
/// 所以 Client 的 .a 是只活一个请求的（处理函数里的 req.arena）也行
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
            r.conn.io = io.blocking(); // 连它时的事件循环可能已经没了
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

// 重定向去的还是原来那一家：主机、端口、协议都一样；从 http 升到 https（都是默认端口）也算
fn same_place(from: Url, to: Url) bool {
    if (!text.ascii.eql_ignore_case(from.host, to.host)) return false;
    const was = text.ascii.eql_ignore_case(from.scheme, "https");
    const now = text.ascii.eql_ignore_case(to.scheme, "https");
    return if (was == now) from.port == to.port else now and from.port == 80 and to.port == 443;
}

// 重定向以后还带着的头：换了一家就不带登录的凭据（不然谁都能靠一个重定向把它骗走；curl、Go、浏览器都这样），正文没了就不带说正文的
fn still_sent(a: mem.Allocator, headers: []const Header, trusted: bool, content: bool) []const Header {
    var out = List(Header).init(a);
    for h in headers {
        const secret = is_any(h.name, &.{ "authorization", "cookie", "proxy-authorization" });
        const about = is_any(h.name, &.{ "content-type", "content-encoding", "content-language", "content-location" });
        if ((secret and !trusted) or (about and !content)) continue;
        out.push(h);
    }
    return out.to_owned_slice();
}

fn is_any(name: []const u8, names: []const []const u8) bool {
    for x in names { if (text.ascii.eql_ignore_case(name, x)) return true; }
    return false;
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

fn said_charset(content_type: []const u8) ?charset.Charset {
    return charset.Charset.from_name(param_of(content_type, "charset") ?? return null);
}

fn wait_said(said: []const u8) ?time.Duration {
    if (fmt.parse_int(u32, said)) |s| return .from_secs(s) else |_| {}
    const at = time.DateTime.from_text(said, "EEE, dd MMM yyyy HH:mm:ss 'GMT'") catch return null;
    return at - time.DateTime.now_utc(); // 已经过了的是 0
}

extern fn bs_error_about(text: [*]const u8, n: usize) void; // std.diag 的 error_about：错误附带的话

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
    /// 这个响应是哪个网址回的：跟着重定向走过的话是最后那个（页面里的相对链接照它拼：http.join_url）
    @also_called("final_url", "effective_url", "request_url") url: []const u8 = "",
    json_options: json.Options = .{}, // 同 Client.json_options
    https: bool = false,
    port: u16 = 0,
    host_buf: [256]u8 = undefined,
    host_len: usize = 0,

    /// 状态码
    @also_called("status_code", "code")
    pub fn status(self: *const Response) u16 { return self.head.status; }

    /// 办成了：状态码是 200～299
    @also_called("is_ok", "is_success", "success")
    pub fn ok(self: *const Response) bool { return self.head.status in [200..299]; }

    /// 没办成（状态码不是 2xx）就是 error.bad_status，带着状态、网址、对面说的头一句；办成了什么也不做，正文还没动——
    ///     const res = try c.fetch(url, .{});
    ///     defer res.deinit();
    ///     try res.expect_ok();   // error.bad_status: '404 Not Found from https://x.y/pets/9: no such pet'
    /// 有的状态要自己办（404 当没有）的先看 status()
    @also_called(
        "raise_for_status", "error_for_status", "ensure_success", "ensure_ok", "check_status", "check_ok",
        "throw_for_status"
    )
    pub fn expect_ok(self: *Response) !void {
        if (self.ok()) return;
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        const a = arena.allocator();
        const body = self.read_text(a, 64 << 10) catch "";
        const page = (self.header("content-type") ?? "").contains("html"); // 出错的网页：没什么可看的
        const words = if (page) "" else text.clip(body.trim().replace(a, "\n", " "), 200);
        // 网址里的密钥不进日志：? 后面的、用户名密码都不写
        const at = self.url.before("?").before("#");
        const host = (at.index_of("://") ?? 0) + 3;
        const end = at[#min(host, at.len)..].index_of("/") ?? at.len -| host;
        const user = if (host < at.len) at[host .. host + end].last_index_of("@") else null;
        const shown = if (user) |u| fmt.alloc_print(a, $"{at[0..host]}{at[host + u + 1 ..]}") else at;
        const said = fmt.alloc_print(
            a,
            $"{self.head.status} {status_reason(self.head.status)} from {shown}{if (words.len != 0) ": " else ""}{words}"
        );
        bs_error_about(said.ptr, said.len);
        return error.bad_status;
    }

    /// 叫 name 的头字段（不分大小写）；没有是 null
    @also_called("get_header")
    pub fn header(self: *const Response, name: []const u8) ?[]const u8 { return self.head.get(name); }

    // 读写不成是因为到时间了：报 timed_out
    fn reason(self: *const Response, e: anyerror) anyerror {
        return if (self.conn.failure == error.timed_out) error.timed_out else e;
    }

    /// 那边说过多久再来（429、503 常带的 Retry-After：几秒，或者到哪一刻）；没说、看不懂是 null。
    /// 重试时至少等这么久：try tries.wait(fs, error.not_now, res.retry_after() ?? .{})（tries 是 io.Retry）
    pub fn retry_after(self: *const Response) ?time.Duration {
        return wait_said(self.header("retry-after") ?? return null);
    }

    // 正文（gzip / deflate / zstd 的已经解开）。读的时候到了 timeout 也是 read_failed（conn.failure 是 timed_out）；read_all 直接报 timed_out
    pub fn reader(self: *Response) io.Reader {
        if (self.decomp) |*d| return d.reader();
        return self.body.reader();
    }

    // 正文整个读进来（超过 limit 是 body_too_large；不写同 Client.get，16 MB）
    @also_called("body", "content", "read_body")
    pub fn read_all(self: *Response, a: mem.Allocator, limit: usize = 16 << 20) ![]u8 {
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

    /// 正文当文字读，不管那边是什么编码都转成 UTF-8：照 Content-Type 里的 charset；没写、写错的照内容（BOM、网页的 <meta charset>、猜）
    @also_called("text")
    pub fn read_text(self: *Response, a: mem.Allocator, limit: usize = 16 << 20) ![]u8 {
        const body = try self.read_all(a, limit);
        const from = said_charset(self.header("content-type") ?? "") ?? charset.guess(body);
        if (from == .utf_8 and !body.starts_with("\xef\xbb\xbf") and text.first_invalid(body) == null) return body; // 绝大多数
        defer mem.free(a, body);
        return charset.decode(a, body, from);
    }

    /// 正文是事件流（text/event-stream）的：一条条读，var events = res.events(a); while (try events.next()) |e| …
    @also_called("event_stream", "sse", "event_source", "iter_events")
    pub fn events(self: *Response, a: mem.Allocator) EventReader { return .{ .a, .in = self.reader() }; }

    /// 正文当 JSON 读成 T（字从 a 分配）
    @also_called("body_json", "get_json", "decode_json")
    pub fn read_json(self: *Response, T: type, a: mem.Allocator, limit: usize = 16 << 20) !T {
        const body = try self.read_all(a, limit);
        defer mem.free(a, body);
        return json.parse(T, a, body, self.json_options);
    }

    // 用完了：能复用的放回池里（对面说了 keep-alive、正文读完了或者剩得不多），别的关掉
    pub fn deinit(self: *Response) void {
        mem.free(self.a, self.url);
        self.url = "";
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
import .local.{with_server};
import .server.{Server, Request};
import .serve.{serve_on};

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
            defer m.deinit();
            if (m.kind == .text) try ws.send_text(m.data) else try ws.send_binary(m.data);
        }
        return;
    }
    if (t == "/gbk" or t == "/page") {
        const kind = if (t == "/gbk") "text/plain; charset=GB2312" else "text/html";
        const body = if (t == "/gbk") "\xc4\xe3\xba\xc3" else "<meta charset=shift_jis>\x93\xfa\x96\x7b";
        return req.respond(200, &.{.{ .name = "Content-Type", .value = kind }}, body);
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
    for x in [_][2][]const u8{
        .{ "gbk", "你好" },
        .{ "page", "<meta charset=shift_jis>日本" },
        .{ "hello", "hello" }
    } {
        const r = try c.fetch(try fmt.buf_print(&ub, $"http://127.0.0.1:{port}/{x[0]}"), .{});
        defer r.deinit();
        const s = try r.read_text(a);
        defer mem.free(a, s);
        try #expect(s == x[1]);
    }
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

test "Client.json_options：发的、收的 JSON 都照它写" {
    const a = testing.allocator();
    const Pet = struct { pet_id: u32, nick_name: ?[]const u8 = null };
    try with_server(a, |r| => {
        var room: [200]u8 = undefined;
        const n = try r.reader().read(&room);
        return r.respond(200, &.{}, if (room[0..n] == "{\"petId\":7}") "{\"petId\":8,\"nickName\":\"x\"}" else "{}");
    }, |s| => {
        var c = s.client();
        c.json_options = .{ .case = .camel, .omit_null = true };
        const res = try c.send_json(s.url("/pets"), Pet{ .pet_id = 7 });
        defer res.deinit();
        const back = try res.read_json(Pet, s.a);
        try #expect(back.pet_id == 8 and back.nick_name == "x");
    });
}

test "expect_ok：办成了不动正文，没办成是 bad_status（带的话在用例 run/http_expect_ok 里核对）" {
    const a = testing.allocator();
    try with_server(a,
        |r| => if (r.path() == "/ok") r.respond(200, &.{}, "fine") else r.respond(404, &.{}, "no"),
        |s| => {
            const res = try s.fetch("/no");
            defer res.deinit();
            try #expect_error(error.bad_status, res.expect_ok());
            const fine = try s.fetch("/ok");
            defer fine.deinit();
            try fine.expect_ok();
            const body = try fine.read_all(a);
            defer mem.free(a, body);
            try #expect(body == "fine");
        });
}

test "Retry-After：几秒、到哪一刻、过了的、看不懂的" {
    try #expect(wait_said("120") == .from_secs(120) and wait_said("Sun, 06 Nov 1994 08:49:37 GMT").!.ns == 0);
    const later = time.DateTime.now_utc() + .from_minutes(10);
    var buf: [64]u8 = undefined;
    const wait = wait_said(try fmt.buf_print(&buf, $"{later:EEE, dd MMM yyyy HH:mm:ss} GMT")).!;
    try #expect(wait > .from_secs(590) and wait <= .from_secs(600));
    for s in [_][]const u8{ "", "soon", "-5", "2026-12-31" } { try #expect(wait_said(s) == null); }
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
    defer m1.deinit();
    try #expect(m1.kind == .text and m1.data == "hello websocket");
    var big = List(u8).init(a);
    defer big.deinit();
    for i in [0..100000) { (big.push(#trunc(u8, i * 13))); }
    try ws.ping("are you there");
    try ws.send_binary(big.items);
    const m2 = (try ws.receive()).!; // 对面的 pong 跳过了
    defer m2.deinit();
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
    // 夹着换行的不能放过去：GET /a HTTP/1.1\r\nX: … 就多出一个头
    for x in [_][]const u8{ "http://h/a HTTP/1.1\r\nX: y", "http://h/\n", "http://h\r/", "http://a b/" } {
        try #expect_error(error.bad_url, parse_url(x));
    }
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const written = Target{ .s = "/你 好/%20?q=a b&x=<1>'[]" };
    try #expect(fmt.alloc_print(arena.allocator(), $"{written}") == "/%E4%BD%A0%20%E5%A5%BD/%20?q=a%20b&x=%3C1%3E'[]");
}

test "join_url：RFC 3986 第 5.4 节的例子" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_].{ []const u8, []const u8 }{
        .{ "g:h", "g:h" }, .{ "g", "http://a/b/c/g" }, .{ "./g", "http://a/b/c/g" }, .{ "g/", "http://a/b/c/g/" },
        .{ "/g", "http://a/g" },
        .{ "//g", "http://g" },
        .{ "?y", "http://a/b/c/d;p?y" },
        .{ "g?y", "http://a/b/c/g?y" },
        .{ "#s", "http://a/b/c/d;p?q#s" }, .{ "g#s", "http://a/b/c/g#s" }, .{ "g?y#s", "http://a/b/c/g?y#s" },
        .{ ";x", "http://a/b/c/;x" }, .{ "g;x?y#s", "http://a/b/c/g;x?y#s" }, .{ "", "http://a/b/c/d;p?q" },
        .{ ".", "http://a/b/c/" }, .{ "./", "http://a/b/c/" }, .{ "..", "http://a/b/" }, .{ "../", "http://a/b/" },
        .{ "../g", "http://a/b/g" },
        .{ "../..", "http://a/" },
        .{ "../../", "http://a/" },
        .{ "../../g", "http://a/g" },
        .{ "../../../g", "http://a/g" },
        .{ "/./g", "http://a/g" },
        .{ "/../g", "http://a/g" },
        .{ "g.", "http://a/b/c/g." },
        .{ "..g", "http://a/b/c/..g" }, .{ "./../g", "http://a/b/g" }, .{ "./g/.", "http://a/b/c/g/" },
        .{ "g/./h", "http://a/b/c/g/h" }, .{ "g/../h", "http://a/b/c/h" }, .{ "g;x=1/../y", "http://a/b/c/y" },
        .{ "g?y/../x", "http://a/b/c/g?y/../x" }, .{ "g#s/../x", "http://a/b/c/g#s/../x" },
        .{ "/in?next=http://x/", "http://a/in?next=http://x/" }, .{ " g\n", "http://a/b/c/g" }
    };
    for x in cases { try #expect((try join_url(a, "http://a/b/c/d;p?q", x.0)) == x.1); }
    try #expect((try join_url(a, "https://u@h:8", "x")) == "https://u@h:8/x");
    try #expect((try join_url(a, "http://h?p=1", "?p=2")) == "http://h/?p=2");
    try #expect(if (join_url(a, "h/a", "b")) |_| false else |e| e == error.bad_url);
}

test "重定向：去了别处不带登录的凭据，回来也不再带；改成 GET 就不带 Content-Type；resp.url 是最后落在的" {
    try io.run(|fs| => {
        const a = testing.allocator();
        var seen = List(u8).init(a);
        defer seen.deinit();
        const l = try io.TcpListener.listen(fs, io.Address.localhost(0));
        defer l.close(fs);
        const port = try l.port();
        var g = io.Group.init(fs, a);
        defer g.deinit();
        try g.spawn(|seen: *List(u8), fs: io.Io, l: io.TcpListener, port: u16| => {
            serve_on(fs, testing.allocator(), l, .{}, |req| => {
                const sent = |name: []const u8| => if (req.header(name) != null) "+" else "-";
                seen.print($"{req.path()}{sent("authorization")}{sent("x-mine")}{sent("content-type")} ");
                var to: [64]u8 = undefined;
                const next = switch (req.path()) {
                    "/near" => "far",
                    "/far" => fmt.buf_print(&to, $"http://localhost:{port}/away/in?next=http://x/").!, // 另一个主机名
                    "/away/in" => fmt.buf_print(&to, $"//127.0.0.1:{port}/end").!,
                    else => return req.respond_text(200, "end")
                };
                try req.respond(303, &.{.{ .name = "Location", .value = next }});
            }) catch {};
        }, .{ &seen, fs, l, port });
        var c = Client{ .io = fs, .a };
        var ub: [64]u8 = undefined;
        const resp = try c.fetch(try fmt.buf_print(&ub, $"http://127.0.0.1:{port}/near"), .{
            .method = .post,
            .body = "{}",
            .headers = &.{
                .{ .name = "Authorization", .value = "x" },
                .{ .name = "X-Mine", .value = "1" },
                .{ .name = "Content-Type", .value = "a/b" }
            }
        });
        defer resp.deinit();
        try #expect(resp.url.ends_with("/end") and resp.url.starts_with("http://127.0.0.1:"));
        try #expect(seen.items == "/near+++ /far++- /away/in-+- /end-+- ");
        g.cancel();
    });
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

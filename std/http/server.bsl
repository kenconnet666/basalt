//*
一个连接上的 HTTP/1.1 服务器：一个个读请求交给调用方、写响应，连接留不留照两边的头（keep-alive）。
接受连接、并发（一个连接一个任务 / 协程 / 线程）由调用方定；这里只管一个连接。

    var conn = io.stream(sock, fs);
    var srv = http.Server.init(a, conn.reader(), conn.writer(), .{});
    // 用完后调用 srv.deinit()，提前返回也要释放。
    while (try srv.next()) |req| {
        if (req.head.target == "/") try req.respond(200, &.{.{ .name = "Content-Type", .value = "text/plain" }}, "hello")
        else try req.respond(404, &.{}, "");
    }

自动做的：坏的请求回 400（版本不认的 505、头太大的 431）再关；Date、Content-Length / Transfer-Encoding、要关时的 Connection: close；
HEAD 只回头；客户端带了 Expect: 100-continue 的，第一次读正文时先回 100；上一个请求的正文没读完的读掉（太长就关连接），
没回响应的回 500。分帧的头（Transfer-Encoding、Connection）由这里写，调用方给了是 bad_header。
*//

import std.io;
import std.core.mem;
import std.core.time;
import std.core.text;
import std.core.collections.{List, RawList};
import .head.{Encoding, Head, Header, Method, parse_request, reason, status_has_body, check_header, http_date};
import .events.{EventWriter};
import .body.{Input, BodyReader, BodyWriter, Framing, Squeeze, pack_most};
import std.core.base64;
import std.core.fmt;
import std.core.json;
import std.core.seq;
import std.core.text.url.{encode as url_encode};
import std.compress;
import .files.{Range, asked_range, mime_type, under};
import .forms as forms;
import .forms.{Cookie, Parts, form_decode};
import .websocket.{WebSocket, accept_key};

pub const Options = struct {
    max_head: usize = 16 * 1024, // 请求头最大多少（也是读的缓冲）
    drain_limit: u64 = 64 * 1024, // 处理完的请求正文没读完时最多替它读掉多少，再多就关连接
    // 下面两样要 Server.conn 才管用（http.serve 给了）；null 是不限。升级成 WebSocket 以后都不管
    idle: ?time.Duration = comptime time.Duration.from_secs(75), // 等下一个请求的头：一个连上了不说话、一个字节一个字节送头的，不能一直占着
    stall: ?time.Duration = comptime time.Duration.from_secs(60), // 读正文、写响应时，对面多久一点不动就算断了
    /// 对面认 zstd 或者 gzip、又是一千字节以上的文字（网页、JSON、脚本、样式、SVG）时压了再发；respond 和不太大的 respond_file 管，流着发的不管
    compress: bool = true
};

pub const Server = struct {
    a: mem.Allocator,
    in: Input,
    // 写给对面的先攒着，一段响应说完（respond、BodyWriter.flush / finish）一起发：头和正文分两次发就是两个包（TCP_NODELAY 开着），
    // 系统调用也贵——Windows 上发一次六十微秒（2026-12-29 拿压测量的）
    held: *io.BufferedWriter,
    out: io.Writer, // 就是 held
    opts: Options,
    conn: ?*io.Stream(io.TcpStream) = null, // 这个连接的流：给了才限时（Options.idle、stall）
    fs: ?io.Io = null, // 连接跑在哪个 Io 上（http.serve 给；自己管连接的也给上）：Request.fs、WebSocket 的发送用
    head: Head = .{},
    req: Request = undefined,
    active: bool = false, // req 是一个还没收尾的请求
    closed: bool = false,
    scratch: RawList(u8) = .{}, // 拼响应头
    own: mem.Arena, // 这一个请求的内存（Request.arena）：下一个请求来时收回

    pub fn init(a: mem.Allocator, r: io.Reader, w: io.Writer, opts: Options) Server {
        const buf = mem.alloc(a, u8, opts.max_head);
        const held = mem.create(a, io.BufferedWriter);
        held.* = .init(w, mem.alloc(a, u8, 8 * 1024));
        return .{ .a, .in = .{ .r, .buf }, .held, .out = held.writer(), .opts, .own = mem.Arena.init(a) };
    }

    pub fn deinit(self: *Server) void {
        mem.free(self.a, self.in.buf);
        mem.free(self.a, self.held.buf);
        mem.destroy(self.a, self.held);
        self.scratch.deinit(self.a);
        self.own.deinit();
    }

    // 下一个请求；连接关了（或者该关了）是 null。返回的请求到下一次 next 之前有效
    pub fn next(self: *Server) !?*Request {
        if (self.active) {
            self.active = false;
            try self.req.wrap_up();
            if (!self.req.keep_alive) self.closed = true;
        }
        self.own.reset();
        if (self.scratch.cap > 16 << 10) { self.scratch.deinit(self.a); self.scratch = .{}; } // 空等着的连接不占着大块
        if (self.closed) return null;
        if (self.conn) |c| {
            if (c.stopping) return null;
            c.idle = true;
            c.stall = null;
            c.deadline = if (self.opts.idle) |d| time.Instant.now() + d else null;
        }
        defer {
            if (self.conn) |c| {
                c.idle = false;
                c.stall = self.opts.stall;
                c.deadline = null;
            }
        }
        const text_opt = self.in.read_head() catch |e| {
            self.closed = true;
            if (e == error.head_too_large) (self.reject(431));
            if (e == error.read_failed) return e;
            return null;
        };
        const head_text = text_opt;
        if (head_text == null) {
            self.closed = true;
            return null;
        }
        parse_request(head_text, &self.head) catch |e| {
            self.closed = true;
            self.reject(if (e == error.bad_version) 505 else if (e == error.too_many_headers) 431 else 400);
            return null;
        };
        const framing: Framing = if (self.head.chunked) .chunked
            else if (self.head.content_length != null) .length
            else .none;
        self.req = .{
            .srv = self, .arena = self.own.allocator(),
            .head = &self.head,
            .body = BodyReader.init(&self.in, framing, self.head.content_length ?? 0),
            .keep_alive = self.head.keep_alive,
            .fs = self.fs ?? undefined
        };
        self.active = true;
        return &self.req;
    }

    // 坏的请求：回一个只有状态行的响应、关连接（写不出去就算了：反正要关）
    fn reject(self: *Server, status: u16) void {
        self.out.print($"HTTP/1.1 {status} {reason(status)}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            catch return;
        self.out.flush() catch return;
    }
};

extern fn bs_error_about(text: [*]const u8, n: usize) void;

const max_parts = 8; // 一个模式里最多几段会变的

/// 路径里对上的几段（Request.matches 给）：p["id"]。%20、%E9%9A%8F 这种解好了（同 query）；解出来的能有 / 和 ..，
/// 拼成文件的路径以前自己查（静态文件用 respond_dir，它查）
pub const Params = struct {
    names: [max_parts][]const u8 = .{ "", "", "", "", "", "", "", "" },
    values: [max_parts][]const u8 = .{ "", "", "", "", "", "", "", "" },
    n: usize = 0,

    @also_called("param", "path_param")
    pub fn get(self: *const Params, name: []const u8) ?[]const u8 {
        for x, i in self.names[0..self.n], [0..) { if (x == name) return self.values[i]; }
        return null;
    }

    /// 读成整数；没有这一段、不是数、装不下是 null：const id = p.int("id", i64) ?? return req.respond_text(400, "…")
    pub fn int(self: *const Params, name: []const u8, T: type) ?T {
        return fmt.parse_int(T, self.get(name) ?? return null, 10) catch null;
    }

    /// 模式里没写这个名字的停下
    pub fn operator[](self: *const Params, name: []const u8) []const u8 {
        return self.get(name) ?? #panic("http: the route's pattern has no such name");
    }

    fn push(self: *Params, name: []const u8, value: []const u8) void {
        if (self.n == max_parts) #panic("http: a route's pattern has at most 8 names");
        self.names[self.n] = name;
        self.values[self.n] = value;
        self.n += 1;
    }
};

// 路径里的 %XX 解开（没有的不分配；% 后面不对的照原样）
fn path_decode(a: mem.Allocator, s: []const u8) []const u8 {
    return if (s.index_of_byte('%') == null) s else text.url.decode(a, s) catch s;
}

// 写死的模式编译期就查：{id}、<id> 是别的框架的写法，照字面比的话一条也对不上、悄悄地全是 404
fn wrong_route(pattern: []const u8) ?[]const u8 {
    if (!pattern.starts_with("/")) return "a path starts with '/'";
    if (pattern.index_of_any("{}<>[]") != null)
        return "the part of a path that varies is written ':id' ('/todos/:id'), and all the rest of it '*path'";
    if (pattern.contains("?")) return "what's after the '?' isn't in the path: read it with 'req.query(\"name\")'";
    var parts = pattern.trim("/").split("/");
    var n: usize = 0;
    while (parts.next()) |w| {
        if (w == ":") return "a ':' has the name of the part after it: ':id'";
        if (w.starts_with(":") or w.starts_with("*")) n += 1;
        if (n > max_parts) return "a path has room for eight parts that vary";
        if (w.starts_with("*") and parts.next() != null) return "'*path' takes all that's left, nothing comes after it";
    }
    return null;
}

test "写错的模式：{id}、<id>、问号、* 后面还有" {
    for x in [_][]const u8{ "/", "/todos", "/todos/:id", "/:kind/*path", "/static/*", "/标签/:one/" } {
        try #expect(wrong_route(x) == null);
    }
    for x in [_][]const u8{
        "", "todos", "/todos/{id}", "/todos/<int:id>", "/a?b=1", "/*rest/x", "/x/:", "/:a/:b/:c/:d/:e/:f/:g/:h/:i"
    } { try #expect(wrong_route(x) != null); }
}

// 一条路径对不对得上模式：/todos/:id 的 :id 是一段（不能空），最后的 *rest 是剩下的全部；末尾多一个 / 不算不一样。
// 先按 / 分段再解 %XX：段里的 %2F 是字，不是分隔
fn path_matches(a: mem.Allocator, path: []const u8, pattern: []const u8) ?Params {
    var out = Params{};
    var want = pattern.trim("/").split("/");
    var rest = path.trim("/");
    while (want.next()) |w| {
        if (w.starts_with("*")) { out.push(w[1..], path_decode(a, rest)); return out; }
        const end = rest.index_of_byte('/') ?? rest.len;
        const seg = rest[0..end];
        rest = rest[#min(end + 1, rest.len)..];
        if (!w.starts_with(":")) { if (w != seg and w != path_decode(a, seg)) return null; continue; }
        if (seg.len == 0) return null;
        out.push(w[1..], path_decode(a, seg));
    }
    return if (rest.len == 0) out else null;
}

test "路径对模式：一段、剩下的全部、末尾的 /、多一段少一段；%XX 解好，段里的 %2F 是字" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    try #expect(path_matches(a, "/todos/42", "/todos/:id").!["id"] == "42");
    try #expect(path_matches(a, "/todos/", "/todos").!.n == 0 and path_matches(a, "/", "/") != null);
    try #expect(path_matches(a, "/todos", "/todos/:id") == null
        and path_matches(a, "/todos/42/x", "/todos/:id") == null);
    const p = path_matches(a, "/files/a/b.txt", "/:kind/*path").!;
    try #expect(p["kind"] == "files" and p["path"] == "a/b.txt" and p.get("id") == null);
    const t = path_matches(a, "/%E6%A0%87%E7%AD%BE/a%2Fb/c%20d", "/标签/:one/*rest").!;
    try #expect(t["one"] == "a/b" and t["rest"] == "c d");
    try #expect(path_matches(a, "/x/100%", "/x/:n").!["n"] == "100%"); // 写坏的照原样
}

// 照 Accept-Encoding 用哪种压：zstd（写明了认的才给，又快又小；浏览器 2024 年起认）、gzip，都不认是 identity
fn encoding_for(s: []const u8) Encoding {
    if (takes(s, "zstd", false)) return .zstd;
    return if (takes(s, "gzip", true)) .gzip else .identity;
}

// 认不认 what（"gzip;q=0" 是不要）；star：写的是“什么都行”的 * 算不算
fn takes(s: []const u8, what: []const u8, star: bool) bool {
    for one in s.split(",") {
        const name = one.before(";").trim();
        if (!name.eql_ignore_case(what) and !(star and name == "*")) continue;
        const q = one.after("=").trim();
        return !(q in .{ "0", "0.0", "0.00", "0.000" });
    }
    return false;
}

// 压得动的：文字。图片、视频、压缩包本来就压过了
fn is_wordy(kind: []const u8) bool {
    const k = kind.before(";").trim();
    return k.starts_with("text/") and k != "text/event-stream" or k.ends_with("+json") or k.ends_with("+xml")
        or k in .{
            "application/json", "application/javascript", "application/xml", "application/wasm", "image/svg+xml"
        };
}

test "认不认 gzip、是不是文字" {
    for s in [_][]const u8{ "gzip, deflate, br", "br;q=1.0, GZIP;q=0.8", "*", "zstd;q=0, gzip" }
    { try #expect(encoding_for(s) == .gzip); }
    for s in [_][]const u8{ "gzip;q=0, br", "br", "", "x-gzipped" } { try #expect(encoding_for(s) == .identity); }
    try #expect(encoding_for("gzip, deflate, br, zstd") == .zstd and encoding_for("ZSTD;q=0.5") == .zstd);
    try #expect(is_wordy("text/html; charset=utf-8")
        and is_wordy("application/ld+json")
        and !is_wordy("image/png")
        and !is_wordy(""));
}

// 调用方在头里说的正文长度；没说是 null
fn given_length(headers: []const Header) !?u64 {
    for h in headers {
        if (h.name.eql_ignore_case("content-length"))
            return fmt.parse_int(u64, h.value) catch return refuse(h.name);
    }
    return null;
}

// 这个头不能由调用方给（或者给得不对）：错误里带着是哪个
fn refuse(name: []const u8) anyerror {
    bs_error_about(name.ptr, name.len);
    return error.bad_header;
}

pub const Request = struct {
    srv: *Server,
    @arena arena: mem.Allocator, // 这个请求用的内存：处理完一起收回，不用还。要留到以后的（放进列表、缓存）从别处分配
    head: *const Head,
    /// 这个连接跑在哪个 Io 上（http.serve 给）：处理函数里要等的都用它——req.fs.sleep(.from_secs(1))、读写文件、连别的服务
    @also_called("io") fs: io.Io = undefined,
    body: BodyReader,
    keep_alive: bool,
    responded: bool = false,
    continue_sent: bool = false,
    stream: BodyWriter = undefined, // respond_stream 的
    streaming: bool = false,
    @also_called("wrong", "problem") unread: []const u8 = "", // read_json、read_form、read_query 读不成时为什么，给人看的一句："bad JSON: missing_field at $.name (line 1, column 48)"
    more: RawList(Header) = .{}, // add_header、set_cookie 攒着的，回的时候一起写

    /// 方法：.get、.post……（别的方法是 .other，原样的在 head.method_text）
    pub fn method(self: *const Request) Method {
        return self.head.method;
    }

    /// 从哪来的：记日志、限速用。经反向代理来的是代理的地址，真的在 X-Forwarded-For 里（谁都能写，信得过那个代理才看）；
    /// 不是 http.serve 开的连接是 null
    @also_called("remote_addr", "client_ip", "peer", "ip", "remote_address")
    pub fn remote(self: *const Request) ?io.Address {
        const c = self.srv.conn ?? return null;
        return c.s.remote() catch null;
    }

    /// 服务要停了（http.serve 的 .stop）：一直推消息的、分批做的，看到它就收尾
    @also_called("is_shutting_down", "shutting_down", "is_stopping")
    pub fn stopping(self: *const Request) bool {
        const c = self.srv.conn ?? return false;
        return c.stopping;
    }

    /// 叫 name 的头字段（不分大小写）；没有是 null
    @also_called("get_header")
    pub fn header(self: *const Request, name: []const u8) ?[]const u8 {
        return self.head.get(name);
    }

    /// 路径（问号前面的），原样：%20 这种没有解（有中文、空格的用 decoded_path，或者 matches 给的那几段）
    @also_called("url", "uri")
    pub fn path(self: *const Request) []const u8 {
        const t = self.head.target;
        return if (t.index_of_byte('?')) |i| t[0..i] else t;
    }

    /// 路径，%XX 解好了：/tags/%E9%9A%8F%E7%AC%94 是 /tags/随笔。拼成文件的路径以前自己查 ..（静态文件用 respond_dir）
    @also_called("pathname", "path_decoded", "unescaped_path")
    pub fn decoded_path(self: *const Request) []const u8 {
        return path_decode(self.arena, self.path());
    }

    /// 是不是这个方法、路径对不对得上（/todos/:id，最后一段 *rest 是剩下的全部）：对上了给那几段
    ///     if (req.matches(.delete, "/todos/:id")) |p| return self.remove(req, p["id"]);
    @also_called("route", "match", "is")
    pub fn matches(self: *const Request, of: Method, @checked(wrong_route) pattern: []const u8) ?Params {
        return if (self.method() == of) path_matches(self.arena, self.path(), pattern) else null;
    }

    /// 问号后面的一整串，原样（没有是空的）：交给别的去拆——ORM 的 query_pairs、转给别的服务
    @also_called("query_string", "raw_query", "search", "querystring")
    pub fn query_text(self: *const Request) []const u8 { return self.head.target.after("?"); }

    /// 查询里叫 name 的那一项，%xx 和 + 解好（% 后面不对的照原样）；没有是 null。这个请求处理完就没了
    @also_called("query_param", "get_query", "param", "search_param")
    pub fn query(self: *const Request, name: []const u8) ?[]const u8 {
        const t = self.head.target;
        const from = t.index_of_byte('?') ?? return null;
        var it = t[from + 1 ..].split("&");
        while (it.next()) |pair| {
            const eq = pair.index_of_byte('=') ?? pair.len;
            if (pair[0..eq] == name) return form_decode(self.arena, pair[#min(eq + 1, pair.len)..]);
        }
        return null;
    }

    /// 同 query，读成整数：req.query_int("page", u32) ?? 1。没有、不是数、装不下是 null
    pub fn query_int(self: *const Request, name: []const u8, T: type) ?T {
        return fmt.parse_int(T, self.query(name) ?? return null, 10) catch null;
    }

    /// 正文当 JSON 读成 T；字放在这个请求的内存里，要留到以后的给一个分配器。超过 limit 是 body_too_large，写得不对是
    /// bad_request，这两种处理函数照样往外抛就行：serve 回 413、400，400 的正文说是哪个字段、哪一行
    @also_called("json", "body_json", "parse_json", "get_json")
    pub fn read_json(self: *Request, T: type, a: ?mem.Allocator = null, limit: usize = 1 << 20) !T {
        const body = try self.read_all(self.arena, limit);
        var d: json.Diagnostic = .{};
        return json.parse_diag(T, a ?? self.arena, body, .{}, &d) catch |e| {
            self.unread = self.text($"bad JSON: {e} {&d}");
            return error.bad_request;
        };
    }

    /// 网页的表单读成 T：照名字对，平常的表单、带文件的（字段写 http.Upload）都行，各种字段怎么读见 forms.bsl。字都在这个请求的内存里。
    /// 缺了哪个、读不成是 bad_request，照样往外抛：serve 回 400，说是哪一个、为什么。传文件的把 limit 放大
    ///     const f = try req.read_form(struct { name: []const u8, age: ?u8, mail: bool, photo: ?http.Upload });
    @also_called("form", "parse_form", "post_form", "form_data", "read_multipart", "bind_form")
    pub fn read_form(self: *Request, T: type, limit: usize = 1 << 20) !T {
        const kind = self.header("content-type") ?? "";
        const fields = self.form_fields(kind, limit) catch |e| {
            if (e in .{ error.body_too_large, error.read_failed, error.write_failed, error.canceled }) return e;
            self.unread = self.text($"the form is broken ({e})");
            return error.bad_request;
        };
        return forms.fill(T, self.arena, fields, &self.unread) catch return error.bad_request;
    }

    fn form_fields(self: *Request, kind: []const u8, limit: usize) ![]const forms.Field {
        if (kind.contains_ignore_case("multipart/form-data"))
            return forms.split_parts(self.arena, kind, self.reader(), limit as u64);
        return forms.split_pairs(self.arena, try self.read_all(self.arena, limit));
    }

    /// 带文件的表单一段段地读，不整个放进内存：几百兆的上传直接写盘。一共最多收 limit（默认 1 GiB），再多是 body_too_large
    ///     var parts = try req.read_parts();
    ///     while (try parts.next()) |p| {
    ///         if (p.file_name != null) size = try p.save(req.fs, "uploads/1.bin") else title = try p.read_all(req.arena);
    ///     }
    @also_called("multipart", "stream_form", "uploads", "multipart_reader")
    pub fn read_parts(self: *Request, limit: u64 = 1 << 30) !Parts {
        return Parts.init(self.arena, self.reader(), self.header("content-type") ?? "", limit) catch |e| {
            self.unread = self.text($"the form is broken ({e})");
            return error.bad_request;
        };
    }

    /// 问号后面的查询读成 T，同 read_form：const q = try req.read_query(struct { page: u32 = 1, sort: Sort = .new, tag: ?[]const u8 });
    @also_called("bind_query", "parse_query", "query_as", "query_params")
    pub fn read_query(self: *Request, T: type) !T {
        const fields = forms.split_pairs(self.arena, self.query_text()) catch |e| {
            self.unread = self.text($"the query is broken ({e})");
            return error.bad_request;
        };
        return forms.fill(T, self.arena, fields, &self.unread) catch return error.bad_request;
    }

    /// 浏览器带来的叫 name 的 cookie；没有是 null。谁都能改自己的 cookie：里面放猜不出来的会话号，别放“我是管理员”
    @also_called("get_cookie", "cookies")
    pub fn cookie(self: *const Request, name: []const u8) ?[]const u8 {
        return forms.cookie_in(self.arena, self.header("cookie") ?? return null, name);
    }

    /// 让浏览器记住一个 cookie（回应以前叫）：try req.set_cookie(.{ .name = "session", .value = token, .max_age = .from_days(30) });
    pub fn set_cookie(self: *Request, c: Cookie) !void {
        try check_header(.{ .name = c.name, .value = "" });
        try self.add_header("Set-Cookie", self.text($"{&c}"));
    }

    /// 让浏览器忘掉叫 name 的 cookie（set_cookie 时写了 path、domain 的，这里写一样的）
    @also_called("delete_cookie", "remove_cookie", "expire_cookie")
    pub fn clear_cookie(self: *Request, name: []const u8, path: []const u8 = "/", domain: []const u8 = "") !void {
        return self.set_cookie(.{ .name, .value = "", .max_age = comptime .from_secs(0), .path, .domain });
    }

    /// 给还没发的回应多加一个头，不管后面是用哪个 respond_… 回的（跨域、缓存、安全的那些头，在路由前面统一加）
    @also_called("set_header", "response_header", "append_header")
    pub fn add_header(self: *Request, name: []const u8, value: []const u8) !void {
        const h = Header{ .name, .value };
        try check_header(h);
        self.more.push(self.arena, h);
    }

    /// 让浏览器把这个回应存成文件、叫 name，不在页面里打开；写在哪个 respond_… 前面都行。中文的、带引号的名字都对（RFC 6266：新的浏览器看
    /// UTF-8 的那份，老的看去掉了认不得的字的那份）；里面的路径只留最后一段，控制字符去掉
    ///     try req.download_as("十二月 订单.xlsx");
    ///     try req.respond(200, &.{.{ .name = "Content-Type", .value = xlsx_type }}, bytes);
    @also_called("attachment", "as_attachment", "content_disposition", "send_download", "save_as")
    pub fn download_as(self: *Request, name: []const u8) !void {
        const a = self.arena;
        var clean = List(u8).init(a);
        for c in name.after_last("/").after_last("\\") { if (c >= ' ' and c != 0x7f) clean.push(c); }
        const own = if (clean.items.len == 0) "download" else clean.items;
        const plain = mem.dupe(a, u8, own);
        for *c in plain { if (c.* >= 0x80 or c.* in .{ '"', '\\', '%' }) c.* = '_'; }
        const full = if (plain.eql(own)) "" else fmt.alloc_print(a, $"; filename*=UTF-8''{url_encode(a, own)}");
        return self.add_header("Content-Disposition", fmt.alloc_print(a, $"attachment; filename=\"{plain}\"{full}"));
    }

    /// 叫浏览器去 to。默认 303：表单提交完跳走，刷新不会再提交一次；地址永远搬了的写 301。to 是别人给的（?next=…）时先查是不是自己站里的
    @also_called("redirect_to", "see_other", "respond_redirect")
    pub fn redirect(self: *Request, to: []const u8, status: u16 = 303) !void {
        return self.respond(status, &.{.{ .name = "Location", .value = to }});
    }

    /// 拼一段文字，放在这个请求的内存里：req.respond_text(200, req.text($"hello {name}"))
    pub fn text(self: *Request, s: fmt.Interp) []const u8 {
        return fmt.alloc_print(self.arena, s);
    }

    /// 回一段文字、一页 HTML、一个 JSON
    @also_called("send_text", "write_text")
    pub fn respond_text(self: *Request, status: u16, s: []const u8) !void {
        return self.respond(status, &.{.{ .name = "Content-Type", .value = "text/plain; charset=utf-8" }}, s);
    }

    @also_called("send_html", "write_html", "render")
    pub fn respond_html(self: *Request, status: u16, s: []const u8) !void {
        return self.respond(status, &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }}, s);
    }

    @also_called("send_json", "write_json", "reply_json")
    pub fn respond_json(self: *Request, status: u16, v: $T) !void {
        const a = self.srv.a;
        var out: RawList(u8) = .{};
        defer out.deinit(a);
        var w = io.ListWriter{ .list = &out, .a };
        try json.write(w.writer(), v);
        return self.respond(status, &.{.{ .name = "Content-Type", .value = "application/json" }}, out.items);
    }

    // 正文当 io.Reader 读
    pub fn reader(self: *Request) io.Reader {
        return self as io.Reader;
    }

    pub fn read(self: *Request, out: []u8) !usize {
        try self.send_continue();
        return self.body.read(out);
    }

    // 正文全读进来（超过 limit 是 body_too_large）：req.read_all(req.arena)
    @also_called("read_body", "body_text")
    pub fn read_all(self: *Request, a: mem.Allocator, limit: usize = 1 << 20) ![]u8 {
        self.send_continue() catch return error.write_failed;
        return self.body.read_all(a, limit);
    }

    fn send_continue(self: *Request) !void {
        if (!self.head.expect_continue or self.continue_sent or self.responded or self.body.done) return;
        self.continue_sent = true;
        try self.srv.out.write("HTTP/1.1 100 Continue\r\n\r\n");
        try self.srv.out.flush();
    }

    // 回一个整个的响应（自动加 Date、Content-Length；HEAD 只回头）
    @also_called("reply", "send", "send_response")
    pub fn respond(self: *Request, status: u16, headers: []const Header = &.{}, data: []const u8 = "") !void {
        const how = encoding_for(self.header("accept-encoding") ?? "");
        if (try given_length(headers)) |n| { // 说了多长的要对得上（HEAD 没有正文，说的是 GET 会给多长）
            if (n != data.len as u64 and self.head.method != .head) return refuse("Content-Length");
        }
        const small = if (how == .identity) null else self.squeezed(headers, data, how);
        if (small != null) self.says_packed(how);
        const body = small ?? data;
        const sent = if (status_has_body(status) and self.head.method != .head) body else "";
        try self.start(status, headers, if (status_has_body(status)) .length else .none, body.len, sent);
        self.srv.out.flush() catch return error.write_failed;
    }

    // 值得压的压好给回来；太短、不是文字、已经压过的、没变小的是 null
    fn squeezed(self: *Request, headers: []const Header, data: []const u8, how: Encoding) ?[]const u8 {
        if (!self.srv.opts.compress or data.len < 1000 or !self.worth(headers)) return null;
        const out = (if (how == .zstd) compress.zstd.compress(self.arena, data, .{})
            else compress.compress(self.arena, data, .{ .container = .gzip })) catch return null;
        return if (out.len < data.len) out else null;
    }

    // 是文字，也还没压过
    fn worth(self: *const Request, headers: []const Header) bool {
        var kind: []const u8 = "";
        for hs in [_][]const Header{ headers, self.more.items } {
            for h in hs {
                if (h.name.eql_ignore_case("content-encoding") or h.name.eql_ignore_case("content-range")) return false;
                if (h.name.eql_ignore_case("content-type")) kind = h.value;
            }
        }
        return is_wordy(kind);
    }

    fn says_packed(self: *Request, how: Encoding) void {
        self.more.push(self.arena, .{ .name = "Content-Encoding", .value = #tag_name(how) });
        self.more.push(self.arena, .{ .name = "Vary", .value = "Accept-Encoding" });
    }

    // 回响应头，正文边写边发：HTTP/1.1 分块、1.0 写完关连接；写完调 finish（不调的话 next 替它调）。
    // 知道一共多长的在头里写 Content-Length：照它发，下载的那边看得到进度（写多了、写少了都是错）。
    // 小块的先攒着，要对面马上看到就 flush（进度、一行行的日志）。文字的边写边压，同 respond（text/event-stream 不压）
    @also_called("send_stream", "start_stream")
    pub fn respond_stream(self: *Request, status: u16, headers: []const Header) !*BodyWriter {
        const whole = try given_length(headers);
        const framing: Framing = if (!status_has_body(status) or self.head.method == .head) .none
            else if (whole != null) .length
            else if (self.head.version == .http11) .chunked
            else .until_close;
        if (framing == .until_close) self.keep_alive = false;
        const how = encoding_for(self.header("accept-encoding") ?? "");
        const squeeze = framing not in .{ .none, .length } and how != .identity and self.srv.opts.compress
            and self.worth(headers);
        if (squeeze) self.says_packed(how);
        try self.start(status, headers, framing, whole ?? 0);
        self.stream = .{
            .w = self.srv.out, .framing, .left = whole ?? 0, .pack = .{ .list = &self.srv.scratch, .a = self.srv.a }
        };
        if (squeeze) self.stream.squeeze = Squeeze.create(self.arena, &self.stream, how);
        self.streaming = true;
        return &self.stream;
    }

    /// 回一个文件：按扩展名定 Content-Type，边读边发；ETag 对得上回 304，带了 Range 的给那一段（视频能拖）。没有这个文件回 404。
    /// 路径是自己定的；网址里来的用 respond_dir
    @also_called("send_file", "serve_file", "file", "respond_path")
    pub fn respond_file(self: *Request, file: []const u8) !void {
        const st = self.fs.stat(file) catch return self.respond_text(404, "not found\n");
        if (st.is_dir) return self.respond_text(404, "not found\n");
        const a = self.arena;
        // 脚本、样式这些不大的文字：整个读进来，respond 压了再发。两种样子的 ETag 各是各的
        const how = encoding_for(self.header("accept-encoding") ?? "");
        const packed = self.srv.opts.compress and st.size >= 1000 and st.size < 1 << 20 and is_wordy(mime_type(file))
            and self.header("range") == null and how != .identity;
        const tag = fmt.alloc_print(a, $"\"{st.size:x}-{st.modified_ns:x}{if (packed) $"-{#tag_name(how)}" else ""}\"");
        var hs = List(Header).init(a);
        hs.push(.{ .name = "ETag", .value = tag });
        hs.push(.{ .name = "Cache-Control", .value = "no-cache" }); // 每次来问一声，没变就是 304
        hs.push(.{ .name = "Accept-Ranges", .value = "bytes" });
        if (self.header("if-none-match")) |seen|
            if (seen.contains(tag) or seen == "*") return self.respond(304, hs.items);
        hs.push(.{ .name = "Content-Type", .value = mime_type(file) });
        const asked = if (self.head.method in .{ .get, .head }) asked_range(self.header("range"), st.size) else .all;
        if (asked == .outside) {
            hs.push(.{ .name = "Content-Range", .value = fmt.alloc_print(a, $"bytes */{st.size}") });
            return self.respond(416, hs.items);
        }
        var part = Range{ .from = 0, .to = st.size };
        if (asked is .part p) {
            part = p;
            const span = fmt.alloc_print(a, $"bytes {p.from}-{p.to - 1}/{st.size}");
            hs.push(.{ .name = "Content-Range", .value = span });
        }
        if (packed) return self.respond(
            200, hs.items, io.read_file(self.fs, a, file) catch return self.respond_text(404, "not found\n")
        );
        const f = self.fs.open(file, .{}) catch return self.respond_text(404, "not found\n");
        defer self.fs.close(f);
        try self.start(if (asked == .part) 206 else 200, hs.items, .length, (part.to - part.from) as usize);
        if (self.head.method != .head) {
            const buf = mem.alloc(a, u8, 64 * 1024);
            while (part.from < part.to) {
                const room = #min(buf.len as u64, part.to - part.from) as usize;
                const n = self.fs.read_at(f, buf[0..room], part.from) catch 0;
                if (n == 0) { // 读到一半没了（被改短了）：说好的长度给不够，只能断开
                    self.keep_alive = false;
                    return error.write_failed;
                }
                self.srv.out.write(buf[0..n]) catch return error.write_failed;
                part.from += n as u64;
            }
        }
        self.srv.out.flush() catch return error.write_failed;
    }

    /// 网址的路径当 dir 底下的文件回（静态网站）：文件夹给它的 index.html，%xx 解开，.. 这些跑到 dir 外面去的回 404
    ///     try http.serve(.{ .port = 8000 }, |req| => req.respond_dir("public"));
    @also_called("serve_dir", "serve_static", "static_files", "static", "send_dir", "file_server")
    pub fn respond_dir(self: *Request, dir: []const u8) !void {
        const url = self.path();
        const file = under(self.arena, dir, url) ?? return self.respond_text(404, "not found\n");
        const st = self.fs.stat(file) catch return self.respond_text(404, "not found\n");
        if (!st.is_dir) return self.respond_file(file);
        if (url.ends_with("/")) return self.respond_file(fmt.alloc_print(self.arena, $"{file}/index.html"));
        const to = fmt.alloc_print(self.arena, $"{url}/"); // 少了末尾的 /：里面的相对地址会算错，让浏览器带上再来
        return self.respond(301, &.{.{ .name = "Location", .value = to }});
    }

    /// 一直开着的回应，服务器往浏览器推（SSE，那边是 new EventSource(url)）：推一条 events.send("…")，对面走了 send 出错
    ///
    ///     const events = try req.respond_events();
    ///     while (true) {
    ///         try events.send(req.text($"{queue_length()}"));
    ///         try req.fs.sleep(.from_secs(1)); // 只停这一个连接，别的照跑
    ///     }
    @also_called("event_stream", "sse", "events", "server_sent_events")
    pub fn respond_events(self: *Request) !EventWriter {
        const w = try self.respond_stream(200, &.{
            .{ .name = "Content-Type", .value = "text/event-stream" }, .{ .name = "Cache-Control", .value = "no-cache" }
        });
        try w.flush(); // 头先到：那边的 onopen 才来
        return .{ .w };
    }

    // 写状态行和头，后面跟着正文 body（边写边发的没有）
    fn start(
        self: *Request, status: u16, headers: []const Header, framing: Framing, len: u64, body: []const u8 = ""
    ) !void {
        if (self.responded) return error.write_failed;
        // 带了 Expect: 100-continue、我们没读正文就回了：对面可能还要发正文，分不清，关连接
        if (self.head.expect_continue and !self.continue_sent and !self.body.done) self.keep_alive = false;
        const s = &self.srv.scratch;
        s.clear();
        var w = io.ListWriter{ .list = s, .a = self.srv.a };
        const lw = w.writer();
        var date: [29]u8 = undefined;
        const now = time.unix();
        lw.print($"HTTP/1.1 {status} {reason(status)}\r\n") catch return error.out_of_memory;
        if (!seq.items(headers).any(|h| => h.name.eql_ignore_case("date"))) // 转交别人的回应：照他的
            lw.print($"Date: {http_date(&date, if (now > 0) now as u64 else 0)}\r\n") catch return error.out_of_memory;
        var measured = false;
        for h in headers {
            try check_header(h);
            if (h.name.eql_ignore_case("transfer-encoding") or h.name.eql_ignore_case("connection"))
                return refuse(h.name);
            if (h.name.eql_ignore_case("content-length")) { // 有正文的在下面写；HEAD、304 说的是 GET 会给多长；1xx、204 不许有
                if (self.head.method != .head and status != 304) continue;
                measured = true;
            }
            lw.print($"{h.name}: {h.value}\r\n") catch return error.out_of_memory;
        }
        for h in self.more.items { lw.print($"{h.name}: {h.value}\r\n") catch return error.out_of_memory; }
        switch (framing) {
            .length => if (!measured) lw.print($"Content-Length: {len}\r\n") catch return error.out_of_memory,
            .chunked => lw.write("Transfer-Encoding: chunked\r\n") catch return error.out_of_memory,
            else => {},
        }
        if (!self.keep_alive) lw.write("Connection: close\r\n") catch return error.out_of_memory;
        lw.write("\r\n") catch return error.out_of_memory;
        self.responded = true; // 头有错的一个字都没发：还能换一个响应
        const together = body.len <= pack_most; // 头和正文拼在一起，一次发出去
        if (together) s.append_slice(self.srv.a, body);
        self.srv.out.write(s.items) catch return error.write_failed;
        if (!together) self.srv.out.write(body) catch return error.write_failed;
    }

    // 是 WebSocket 的握手（GET、Upgrade: websocket、Connection 里有 upgrade）
    pub fn is_websocket(self: *const Request) bool {
        const h = self.head;
        return h.method == .get and h.has_token("upgrade", "websocket") and h.has_token("connection", "upgrade");
    }

    // 升级成 WebSocket（RFC 6455 第 4.2 节）：查握手、回 101（protocol 是选中的子协议）；之后这个连接归 WebSocket，next 给 null。
    // 不是合法的握手：回 400（版本不对回 426 带上 13）、报 bad_header
    @also_called("upgrade", "accept_websocket", "upgrade_websocket", "websocket_upgrade")
    pub fn websocket(self: *Request, protocol: ?[]const u8 = null) !WebSocket {
        if (!self.is_websocket() or self.responded) {
            try self.respond(400, &.{}, "");
            return error.bad_header;
        }
        if (!((self.head.get("sec-websocket-version") ?? "") == "13")) {
            try self.respond(426, &.{.{ .name = "Sec-WebSocket-Version", .value = "13" }}, "");
            return error.bad_header;
        }
        const key = self.head.get("sec-websocket-key") ?? "";
        var raw: [32]u8 = undefined;
        const n = base64.decode(&raw, key) catch 0;
        if (n != 16) {
            try self.respond(400, &.{}, "");
            return error.bad_header;
        }
        var acc: [28]u8 = undefined;
        const accept = accept_key(&acc, key);
        const w = self.srv.out;
        w.print($"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n")
            catch return error.write_failed;
        if (protocol != null) {
            try check_header(.{ .name = "Sec-WebSocket-Protocol", .value = protocol });
            w.print($"Sec-WebSocket-Protocol: {protocol}\r\n") catch return error.write_failed;
        }
        w.write("\r\n") catch return error.write_failed;
        w.flush() catch return error.write_failed;
        self.responded = true;
        self.keep_alive = false;
        if (self.srv.conn) |c| { // 一条消息等多久都行；发出去的对面一直不收，还是照原来的时间断
            c.stall = null;
            c.write_stall = self.srv.opts.stall;
        }
        self.body = BodyReader.init(&self.srv.in, .until_close, 0);
        return .{
            .a = self.srv.a,
            .r = self.body.reader(),
            .w,
            .client = false,
            .fs = self.srv.fs,
            .conn = self.srv.conn
        };
    }

    // 收尾（next 里调）：没回的回 500，流着的写完，正文没读完的读掉
    fn wrap_up(self: *Request) !void {
        if (!self.responded) {
            self.keep_alive = false;
            try self.respond(500, &.{}, "");
        }
        if (self.streaming) self.stream.finish() catch return error.write_failed;
        if (self.keep_alive and !self.body.drain(self.srv.opts.drain_limit)) self.keep_alive = false;
    }
};

test "查询的一项：%xx 和 + 解好，写得不对的照原样" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    try #expect(form_decode(a, "abc") == "abc" and form_decode(a, "a+b%20%e4%bd%a0%E5%A5%BD") == "a b 你好");
    try #expect(form_decode(a, "100%") == "100%"
        and form_decode(a, "%zz%4") == "%zz%4"
        and form_decode(a, "%41") == "A");
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

// 输出里的 Date 头换成 "Date: -"（时间每次不一样）
fn normalize(a: mem.Allocator, s: []const u8) []u8 {
    var out = List(u8).init(a);
    var rest = s;
    while (rest.index_of("Date: ")) |i| {
        out.append_slice(rest[0 .. i + 6]);
        out.append_slice("-");
        rest = rest[i + 6 + 29 ..];
    }
    out.append_slice(rest);
    return out.to_owned_slice();
}

// 请求流 input 交给服务器，每个请求：回 "方法 目标 正文"（HEAD 也这样回；/stream 分两块流着回；/ignore 不读正文）
fn serve(a: mem.Allocator, input: []const u8) ![]u8 {
    var src = io.BytesReader.init(input);
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    var w = io.ListWriter{ .list = &out, .a };
    var srv = Server.init(a, src.reader(), w.writer(), .{});
    defer srv.deinit();
    while (try srv.next()) |req| {
        if (req.head.target == "/stream") {
            const bw = try req.respond_stream(200, &.{});
            try bw.write("part1,");
            try bw.write("part2");
            try bw.finish();
            continue;
        }
        if (req.head.target == "/ignore") {
            try req.respond(204, &.{}, "");
            continue;
        }
        const data = try req.read_all(a, 1 << 20);
        defer mem.free(a, data);
        var reply: RawList(u8) = .{};
        defer reply.deinit(a);
        var rw = io.ListWriter{ .list = &reply, .a };
        try rw.writer().print($"{req.head.method_text} {req.head.target} {data}");
        try req.respond(200, &.{.{ .name = "X-T", .value = "1" }}, reply.items);
    }
    return normalize(a, out.items);
}

test "http 服务器：连着发的请求、按长度和分块的正文、没读的正文读掉、HEAD、流着回" {
    const a = testing.allocator();
    const input = "GET /a HTTP/1.1\r\nHost: x\r\n\r\nPOST /b HTTP/1.1\r\nContent-Length: 5\r\n\r\nhelloPOST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n3;ext=1\r\nabc\r\n2\r\nde\r\n0\r\nTrailer: x\r\n\r\nPOST /ignore HTTP/1.1\r\nContent-Length: 3\r\n\r\nxyzHEAD /h HTTP/1.1\r\n\r\nGET /stream HTTP/1.1\r\n\r\nGET /last HTTP/1.1\r\nConnection: close\r\n\r\nGET /never HTTP/1.1\r\n\r\n";
    const got = try serve(a, input);
    defer mem.free(a, got);
    const want = "HTTP/1.1 200 OK\r\nDate: -\r\nX-T: 1\r\nContent-Length: 7\r\n\r\nGET /a HTTP/1.1 200 OK\r\nDate: -\r\nX-T: 1\r\nContent-Length: 13\r\n\r\nPOST /b helloHTTP/1.1 200 OK\r\nDate: -\r\nX-T: 1\r\nContent-Length: 13\r\n\r\nPOST /c abcdeHTTP/1.1 204 No Content\r\nDate: -\r\n\r\nHTTP/1.1 200 OK\r\nDate: -\r\nX-T: 1\r\nContent-Length: 8\r\n\r\nHTTP/1.1 200 OK\r\nDate: -\r\nTransfer-Encoding: chunked\r\n\r\nb\r\npart1,part2\r\n0\r\n\r\nHTTP/1.1 200 OK\r\nDate: -\r\nX-T: 1\r\nContent-Length: 10\r\nConnection: close\r\n\r\nGET /last ";
    try #expect(got == want);
}

test "存成文件：名字带中文、引号、路径、换行都对，夹带不了别的头" {
    const a = testing.allocator();
    const asks = [_][2][]const u8{
        .{ "a.txt", "attachment; filename=\"a.txt\"" },
        .{
            "十二月 表.csv",
            "attachment; filename=\"_________ ___.csv\"; filename*=UTF-8''%E5%8D%81%E4%BA%8C%E6%9C%88%20%E8%A1%A8.csv"
        },
        .{ "../x/a\"b.txt", "attachment; filename=\"a_b.txt\"; filename*=UTF-8''a%22b.txt" },
        .{ "a\r\nSet-Cookie: x=1", "attachment; filename=\"aSet-Cookie: x=1\"" },
        .{ "..\\", "attachment; filename=\"download\"" }
    };
    for x in asks {
        var src = io.BytesReader.init("GET / HTTP/1.1\r\n\r\n");
        var out: RawList(u8) = .{};
        defer out.deinit(a);
        var w = io.ListWriter{ .list = &out, .a };
        var srv = Server.init(a, src.reader(), w.writer(), .{});
        defer srv.deinit();
        const req = (try srv.next()).!;
        try req.download_as(x[0]);
        try req.respond_text(200, "");
        const line = out.items.after("Content-Disposition: ").before("\r\n");
        try #expect(line == x[1]);
        try #expect(!out.items.contains("\r\nSet-Cookie"));
    }
}

test "http 服务器：一个响应只写一次——头和正文、流着回的几小块都攒在一起；flush 了的马上走" {
    const a = testing.allocator();
    var src = io.BytesReader.init("GET /a HTTP/1.1\r\n\r\nGET /b HTTP/1.1\r\n\r\nGET /c HTTP/1.1\r\n\r\n");
    var sink = io.Sink{};
    var srv = Server.init(a, src.reader(), sink.writer(), .{});
    defer srv.deinit();
    try (try srv.next()).!.respond_text(200, "hello");
    try #expect(sink.writes == 1);
    const bw = try (try srv.next()).!.respond_stream(200, &.{});
    for _ in [0 as u32 .. 5) { try bw.write("part"); }
    try bw.finish();
    try #expect(sink.writes == 2);
    const slow = try (try srv.next()).!.respond_stream(200, &.{});
    try slow.write("1");
    try slow.flush();
    try #expect(sink.writes == 3);
    try slow.write("2");
    try #expect(try srv.next() == null and sink.writes == 4); // 收尾时一起走
}

test "http 服务器：调用方说了 Content-Length 就照它发；HEAD 原样带上，写多写少、对不上的是错；Date 不写两遍" {
    const a = testing.allocator();
    var src = io.BytesReader.init(
        "GET /a HTTP/1.1\r\nAccept-Encoding: gzip\r\n\r\nHEAD /b HTTP/1.1\r\n\r\nGET /c HTTP/1.1\r\n\r\nGET /d HTTP/1.1\r\n\r\n"
    );
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    var w = io.ListWriter{ .list = &out, .a };
    var srv = Server.init(a, src.reader(), w.writer(), .{});
    defer srv.deinit();
    const five = [_]Header{
        .{ .name = "content-length", .value = "5" },
        .{ .name = "Date", .value = "Thu, 31 Dec 2026 15:00:00 GMT" }
    };
    const bw = try (try srv.next()).!.respond_stream(200, &five);
    try bw.write("hel");
    try bw.write("lo");
    try bw.finish();
    const head = (try srv.next()).!;
    _ = try head.respond_stream(200, five[0..1]);
    const third = (try srv.next()).!;
    try #expect_error(error.bad_header, third.respond(200, five[0..1], "four"));
    try third.respond(200, five[0..1], "whole");
    const last = try (try srv.next()).!.respond_stream(200, five[0..1]);
    try last.write("1234");
    try #expect_error(error.write_failed, last.finish());
    const got = normalize(a, out.items);
    defer mem.free(a, got);
    try #expect(got.starts_with("HTTP/1.1 200 OK\r\nDate: -\r\nContent-Length: 5\r\n\r\nhelloHTTP/1.1 200 OK\r\nDate: -\r\ncontent-length: 5\r\n\r\n"));
    try #expect(got.contains("Content-Length: 5\r\n\r\nwhole"));
}

test "http 服务器：坏的请求回 400 / 505 / 431 再关；HTTP/1.0 回完就关；100-continue" {
    const a = testing.allocator();
    const bad = try serve(a, "GET / HTTP/1.1\r\nBad Header: x\r\n\r\nGET /next HTTP/1.1\r\n\r\n");
    defer mem.free(a, bad);
    try #expect(bad == "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    const v2 = try serve(a, "GET / HTTP/2.0\r\n\r\n");
    defer mem.free(a, v2);
    try #expect(v2.starts_with("HTTP/1.1 505 "));
    var big = List(u8).init(a);
    defer big.deinit();
    big.append_slice("GET / HTTP/1.1\r\nX: ");
    for _ in [0..20000) { (big.push('a')); }
    big.append_slice("\r\n\r\n");
    const huge = try serve(a, big.items);
    defer mem.free(a, huge);
    try #expect(huge.starts_with("HTTP/1.1 431 "));
    const old = try serve(a, "GET /x HTTP/1.0\r\n\r\nGET /y HTTP/1.0\r\n\r\n");
    defer mem.free(a, old);
    try #expect(old == "HTTP/1.1 200 OK\r\nDate: -\r\nX-T: 1\r\nContent-Length: 7\r\nConnection: close\r\n\r\nGET /x ");
    const cont = try serve(
        a, "PUT /p HTTP/1.1\r\nExpect: 100-continue\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
    );
    defer mem.free(a, cont);
    try #expect(cont.starts_with("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\n") and cont.ends_with("PUT /p ok"));
}

test "流着发的文字边写边压：对面认什么用什么，flush 以后前面的马上解得出来；不是文字的、不认的照原样" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    for want in [_]Encoding{ .identity, .gzip, .zstd } {
        const accepts = if (want == .identity) "br" else if (want == .gzip) "gzip" else "gzip, zstd";
        const head = fmt.alloc_print(al, $"GET /export HTTP/1.1\r\nHost: x\r\nAccept-Encoding: {accepts}\r\n\r\n");
        var in = io.BytesReader.init(head);
        var got = RawList(u8){};
        var out = io.ListWriter{ .list = &got, .a = al };
        var srv = Server.init(a, in.reader(), out.writer(), .{});
        defer srv.deinit();
        const req = (try srv.next()).!;
        const w = try req.respond_stream(200, &.{.{ .name = "Content-Type", .value = "application/json" }});
        for i in [0 as u32 .. 500) { try w.writer().print($"{{\"id\":{i},\"name\":\"row {i}\"}}\n"); }
        try w.flush();
        const early = got.items.len;
        try w.writer().print($"the end");
        try w.finish();
        try #expect(early > 300 and got.items.len > early);
        const at = got.items.index_of("\r\n\r\n").! + 4;
        const said = got.items[0..at];
        try #expect(said.contains("Content-Encoding: ") == (want != .identity));
        var body = RawList(u8){}; // 拆掉分块
        var rest: []const u8 = got.items[at..];
        while (true) {
            const line = rest.index_of("\r\n").!;
            const n = try fmt.parse_int(usize, rest[0..line], 16);
            if (n == 0) break;
            body.append_slice(al, rest[line + 2 .. line + 2 + n]);
            rest = rest[line + 4 + n ..];
        }
        const text_out: []const u8 = switch (want) {
            .gzip => try compress.decompress(al, body.items, .gzip),
            .zstd => try compress.zstd.decompress(al, body.items),
            else => body.items
        };
        try #expect(text_out.ends_with("\"row 499\"}\nthe end") and text_out.starts_with("{\"id\":0,"));
        if (want != .identity) try #expect(body.items.len < text_out.len / 4);
    }
}

//*
一个连接上的 HTTP/1.1 服务器：一个个读请求交给调用方、写响应，连接留不留照两边的头（keep-alive）。
接受连接、并发（一个连接一个任务 / 协程 / 线程）由调用方定；这里只管一个连接。

    var conn = io.stream(sock, fs);
    var srv = try http.Server.init(a, conn.reader(), conn.writer(), .{});
    // 用完后调用 srv.deinit()，提前返回也要释放。
    while (try srv.next()) |req| {
        if (req.head.target == "/") try req.respond(200, &.{.{ .name = "Content-Type", .value = "text/plain" }}, "hello")
        else try req.respond(404, &.{}, "");
    }

自动做的：坏的请求回 400（版本不认的 505、头太大的 431）再关；Date、Content-Length / Transfer-Encoding、要关时的 Connection: close；
HEAD 只回头；客户端带了 Expect: 100-continue 的，第一次读正文时先回 100；上一个请求的正文没读完的读掉（太长就关连接），
没回响应的回 500。分帧的头（Content-Length、Transfer-Encoding、Connection）由这里写，调用方给了是 bad_header。
*//

import std.io;
import std.core.mem;
import std.core.time;
import std.core.text;
import std.core.collections.{List};
import .head.{Head, Header, Error, parse_request, reason, status_has_body, check_header, http_date};
import .body.{Input, BodyReader, BodyWriter, Framing};
import std.core.base64;
import .websocket.{WebSocket, accept_key};

pub const Options = struct {
    max_head: usize = 16 * 1024, // 请求头最大多少（也是读的缓冲）
    drain_limit: u64 = 64 * 1024, // 处理完的请求正文没读完时最多替它读掉多少，再多就关连接
};

pub const Server = struct {
    a: mem.Allocator,
    in: Input,
    out: io.Writer,
    opts: Options,
    head: Head = .{},
    req: Request = undefined,
    active: bool = false, // req 是一个还没收尾的请求
    closed: bool = false,
    scratch: List(u8) = .{}, // 拼响应头

    pub fn init(a: mem.Allocator, r: io.Reader, w: io.Writer, opts: Options) mem.Error!Server {
        const buf = mem.alloc(a, u8, opts.max_head) catch |err| return err;
        return .{ .a, .in = .{ .r, .buf }, .out = w, .opts };
    }

    pub fn deinit(self: *Server) void {
        mem.free(self.a, self.in.buf);
        self.scratch.deinit(self.a);
    }

    // 下一个请求；连接关了（或者该关了）是 null。返回的请求到下一次 next 之前有效
    pub fn next(self: *Server) Error!?*Request {
        if (self.active) {
            self.active = false;
            self.req.wrap_up() catch |err| return err;
            if (!self.req.keep_alive) self.closed = true;
        }
        if (self.closed) return null;
        const text_opt = self.in.read_head() catch |e| {
            self.closed = true;
            if (e == error.head_too_large) (self.reject(431) catch |err| return err);
            if (e == error.read_failed) return e;
            return null;
        };
        const head_text = text_opt orelse {
            self.closed = true;
            return null;
        };
        parse_request(head_text, &self.head) catch |e| {
            self.closed = true;
            self.reject(if (e == error.bad_version) 505 else if (e == error.too_many_headers) 431 else 400) catch |err| return err;
            return null;
        };
        const framing: Framing = if (self.head.chunked) .chunked else if (self.head.content_length != null) .length else .none;
        self.req = .{
            .srv = self,
            .head = &self.head,
            .body = BodyReader.init(&self.in, framing, self.head.content_length orelse 0),
            .keep_alive = self.head.keep_alive,
        };
        self.active = true;
        return &self.req;
    }

    // 坏的请求：回一个只有状态行的响应、关连接（写不出去就算了：反正要关）
    fn reject(self: *Server, status: u16) Error!void {
        self.out.print($"HTTP/1.1 {status} {reason(status)}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch return;
        self.out.flush() catch return;
    }
};

pub const Request = struct {
    srv: *Server,
    head: *const Head,
    body: BodyReader,
    keep_alive: bool,
    responded: bool = false,
    continue_sent: bool = false,
    stream: BodyWriter = undefined, // respond_stream 的
    streaming: bool = false,

    // 正文当 io.Reader 读
    pub fn reader(self: *Request) io.Reader {
        return self as io.Reader;
    }

    pub fn read(self: *Request, out: []u8) io.Error!usize {
        self.send_continue() catch |err| return err;
        return self.body.read(out);
    }

    // 正文全读进来（超过 limit 是 body_too_large）
    pub fn read_all(self: *Request, a: mem.Allocator, limit: usize) Error![]u8 {
        self.send_continue() catch return error.write_failed;
        return self.body.read_all(a, limit);
    }

    fn send_continue(self: *Request) io.Error!void {
        if (!self.head.expect_continue or self.continue_sent or self.responded or self.body.done) return;
        self.continue_sent = true;
        self.srv.out.write("HTTP/1.1 100 Continue\r\n\r\n") catch |err| return err;
        self.srv.out.flush() catch |err| return err;
    }

    // 回一个整个的响应（自动加 Date、Content-Length；HEAD 只回头）
    pub fn respond(self: *Request, status: u16, headers: []const Header, data: []const u8) Error!void {
        self.start(status, headers, if (status_has_body(status)) .length else .none, data.len) catch |err| return err;
        if (status_has_body(status) and self.head.method != .head) self.srv.out.write(data) catch return error.write_failed;
        self.srv.out.flush() catch return error.write_failed;
    }

    // 回响应头，正文边写边发：HTTP/1.1 分块、1.0 写完关连接；写完调 finish（不调的话 next 替它调）
    pub fn respond_stream(self: *Request, status: u16, headers: []const Header) Error!*BodyWriter {
        const framing: Framing = if (!status_has_body(status) or self.head.method == .head) .none else if (self.head.version == .http11) .chunked else .until_close;
        if (framing == .until_close) self.keep_alive = false;
        self.start(status, headers, framing, 0) catch |err| return err;
        self.stream = .{ .w = self.srv.out, .framing };
        self.streaming = true;
        return &self.stream;
    }

    // 写状态行和头
    fn start(self: *Request, status: u16, headers: []const Header, framing: Framing, len: usize) Error!void {
        if (self.responded) return error.write_failed;
        self.responded = true;
        // 带了 Expect: 100-continue、我们没读正文就回了：对面可能还要发正文，分不清，关连接
        if (self.head.expect_continue and !self.continue_sent and !self.body.done) self.keep_alive = false;
        const s = &self.srv.scratch;
        s.clear();
        var w = io.ListWriter{ .list = s, .a = self.srv.a };
        const lw = w.writer();
        var date: [29]u8 = undefined;
        const now = time.DateTime.now_utc().to_unix();
        lw.print($"HTTP/1.1 {status} {reason(status)}\r\nDate: {http_date(&date, if (now > 0) now as u64 else 0)}\r\n") catch return error.out_of_memory;
        for (headers) |h| {
            check_header(h) catch |err| return err;
            if (text.ascii.eql_ignore_case(h.name, "content-length") or text.ascii.eql_ignore_case(h.name, "transfer-encoding") or text.ascii.eql_ignore_case(h.name, "connection")) return error.bad_header;
            lw.print($"{h.name}: {h.value}\r\n") catch return error.out_of_memory;
        }
        switch (framing) {
            .length => lw.print($"Content-Length: {len}\r\n") catch return error.out_of_memory,
            .chunked => lw.write("Transfer-Encoding: chunked\r\n") catch return error.out_of_memory,
            else => {},
        }
        if (!self.keep_alive) lw.write("Connection: close\r\n") catch return error.out_of_memory;
        lw.write("\r\n") catch return error.out_of_memory;
        self.srv.out.write(s.items) catch return error.write_failed;
    }

    // 是 WebSocket 的握手（GET、Upgrade: websocket、Connection 里有 upgrade）
    pub fn is_websocket(self: *const Request) bool {
        const h = self.head;
        return h.method == .get and h.has_token("upgrade", "websocket") and h.has_token("connection", "upgrade");
    }

    // 升级成 WebSocket（RFC 6455 第 4.2 节）：查握手、回 101（protocol 是选中的子协议）；之后这个连接归 WebSocket，next 给 null。
    // 不是合法的握手：回 400（版本不对回 426 带上 13）、报 bad_header
    pub fn websocket(self: *Request, protocol: ?[]const u8) Error!WebSocket {
        if (!self.is_websocket() or self.responded) {
            self.respond(400, &.{}, "") catch |err| return err;
            return error.bad_header;
        }
        if (!((self.head.get("sec-websocket-version") orelse "") == "13")) {
            self.respond(426, &.{.{ .name = "Sec-WebSocket-Version", .value = "13" }}, "") catch |err| return err;
            return error.bad_header;
        }
        const key = self.head.get("sec-websocket-key") orelse "";
        var raw: [32]u8 = undefined;
        const n = base64.decode(&raw, key) catch 0;
        if (n != 16) {
            self.respond(400, &.{}, "") catch |err| return err;
            return error.bad_header;
        }
        var acc: [28]u8 = undefined;
        const accept = accept_key(&acc, key);
        const w = self.srv.out;
        w.print($"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n") catch return error.write_failed;
        if (protocol) |p| {
            check_header(.{ .name = "Sec-WebSocket-Protocol", .value = p }) catch |err| return err;
            w.print($"Sec-WebSocket-Protocol: {p}\r\n") catch return error.write_failed;
        }
        w.write("\r\n") catch return error.write_failed;
        w.flush() catch return error.write_failed;
        self.responded = true;
        self.keep_alive = false;
        self.body = BodyReader.init(&self.srv.in, .until_close, 0);
        return .{ .a = self.srv.a, .r = self.body.reader(), .w, .client = false };
    }

    // 收尾（next 里调）：没回的回 500，流着的写完，正文没读完的读掉
    fn wrap_up(self: *Request) Error!void {
        if (!self.responded) {
            self.keep_alive = false;
            self.respond(500, &.{}, "") catch |err| return err;
        }
        if (self.streaming) self.stream.finish() catch return error.write_failed;
        if (self.keep_alive and !self.body.drain(self.srv.opts.drain_limit)) self.keep_alive = false;
    }
};

// ---------------------------------------------------------------- 测试

import std.core.testing;

// 输出里的 Date 头换成 "Date: -"（时间每次不一样）
fn normalize(a: mem.Allocator, s: []const u8) anyerror![]u8 {
    var out: List(u8) = .{};
    const outcome: anyerror![]u8 = finish_value: {
        var rest = s;
        while (rest.index_of("Date: ")) |i| {
            out.append_slice(a, rest[0 .. i + 6]) catch |err| break :finish_value err;
            out.append_slice(a, "-") catch |err| break :finish_value err;
            rest = rest[i + 6 + 29 ..];
        }
        out.append_slice(a, rest) catch |err| break :finish_value err;
        break :finish_value out.to_owned_slice(a);
    };
    if (outcome) |_| {} else |_| { out.deinit(a); }
    return outcome;
}

// 请求流 input 交给服务器，每个请求：回 "方法 目标 正文"（HEAD 也这样回；/stream 分两块流着回；/ignore 不读正文）
fn serve(a: mem.Allocator, input: []const u8) anyerror![]u8 {
    var src = io.BytesReader.init(input);
    var out: List(u8) = .{};
    var w = io.ListWriter{ .list = &out, .a };
    var srv = Server.init(a, src.reader(), w.writer(), .{}) catch |err| { out.deinit(a); return err; };
    const outcome: anyerror![]u8 = finish_value: {
        while (srv.next() catch |err| break :finish_value err) |req| {
            if (req.head.target == "/stream") {
                const bw = req.respond_stream(200, &.{}) catch |err| break :finish_value err;
                bw.write("part1,") catch |err| break :finish_value err;
                bw.write("part2") catch |err| break :finish_value err;
                bw.finish() catch |err| break :finish_value err;
                continue;
            }
            if (req.head.target == "/ignore") {
                req.respond(204, &.{}, "") catch |err| break :finish_value err;
                continue;
            }
            const data = req.read_all(a, 1 << 20) catch |err| break :finish_value err;
            var reply: List(u8) = .{};
            var rw = io.ListWriter{ .list = &reply, .a };
            rw.writer().print($"{req.head.method_text} {req.head.target} {data}") catch |err| { reply.deinit(a); mem.free(a, data); break :finish_value err; };
            req.respond(200, &.{.{ .name = "X-T", .value = "1" }}, reply.items) catch |err| { reply.deinit(a); mem.free(a, data); break :finish_value err; };
            reply.deinit(a);
            mem.free(a, data);
        }
        break :finish_value normalize(a, out.items);
    };
    srv.deinit();
    out.deinit(a);
    return outcome;
}

test "http 服务器：连着发的请求、按长度和分块的正文、没读的正文读掉、HEAD、流着回" {
    const a = testing.allocator();
    const input = "GET /a HTTP/1.1\r\nHost: x\r\n\r\nPOST /b HTTP/1.1\r\nContent-Length: 5\r\n\r\nhelloPOST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n3;ext=1\r\nabc\r\n2\r\nde\r\n0\r\nTrailer: x\r\n\r\nPOST /ignore HTTP/1.1\r\nContent-Length: 3\r\n\r\nxyzHEAD /h HTTP/1.1\r\n\r\nGET /stream HTTP/1.1\r\n\r\nGET /last HTTP/1.1\r\nConnection: close\r\n\r\nGET /never HTTP/1.1\r\n\r\n";
    const got = serve(a, input) catch |err| return err;
    const want = "HTTP/1.1 200 OK\r\nDate: -\r\nX-T: 1\r\nContent-Length: 7\r\n\r\nGET /a HTTP/1.1 200 OK\r\nDate: -\r\nX-T: 1\r\nContent-Length: 13\r\n\r\nPOST /b helloHTTP/1.1 200 OK\r\nDate: -\r\nX-T: 1\r\nContent-Length: 13\r\n\r\nPOST /c abcdeHTTP/1.1 204 No Content\r\nDate: -\r\n\r\nHTTP/1.1 200 OK\r\nDate: -\r\nX-T: 1\r\nContent-Length: 8\r\n\r\nHTTP/1.1 200 OK\r\nDate: -\r\nTransfer-Encoding: chunked\r\n\r\n6\r\npart1,\r\n5\r\npart2\r\n0\r\n\r\nHTTP/1.1 200 OK\r\nDate: -\r\nX-T: 1\r\nContent-Length: 10\r\nConnection: close\r\n\r\nGET /last ";
    #expect(got == want) catch |err| { mem.free(a, got); return err; };
    mem.free(a, got);
}

test "http 服务器：坏的请求回 400 / 505 / 431 再关；HTTP/1.0 回完就关；100-continue" {
    const a = testing.allocator();
    const bad = serve(a, "GET / HTTP/1.1\r\nBad Header: x\r\n\r\nGET /next HTTP/1.1\r\n\r\n") catch |err| return err;
    #expect(bad == "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch |err| { mem.free(a, bad); return err; };
    const v2 = serve(a, "GET / HTTP/2.0\r\n\r\n") catch |err| { mem.free(a, bad); return err; };
    #expect(v2.starts_with("HTTP/1.1 505 ")) catch |err| { mem.free(a, v2); mem.free(a, bad); return err; };
    var big: List(u8) = .{};
    big.append_slice(a, "GET / HTTP/1.1\r\nX: ") catch |err| { big.deinit(a); mem.free(a, v2); mem.free(a, bad); return err; };
    for (0..20000) |_| (big.push(a, 'a') catch |err| { big.deinit(a); mem.free(a, v2); mem.free(a, bad); return err; });
    big.append_slice(a, "\r\n\r\n") catch |err| { big.deinit(a); mem.free(a, v2); mem.free(a, bad); return err; };
    const huge = serve(a, big.items) catch |err| { big.deinit(a); mem.free(a, v2); mem.free(a, bad); return err; };
    #expect(huge.starts_with("HTTP/1.1 431 ")) catch |err| { mem.free(a, huge); big.deinit(a); mem.free(a, v2); mem.free(a, bad); return err; };
    const old = serve(a, "GET /x HTTP/1.0\r\n\r\nGET /y HTTP/1.0\r\n\r\n") catch |err| { mem.free(a, huge); big.deinit(a); mem.free(a, v2); mem.free(a, bad); return err; };
    #expect(old == "HTTP/1.1 200 OK\r\nDate: -\r\nX-T: 1\r\nContent-Length: 7\r\nConnection: close\r\n\r\nGET /x ") catch |err| { mem.free(a, old); mem.free(a, huge); big.deinit(a); mem.free(a, v2); mem.free(a, bad); return err; };
    const cont = serve(a, "PUT /p HTTP/1.1\r\nExpect: 100-continue\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok") catch |err| { mem.free(a, old); mem.free(a, huge); big.deinit(a); mem.free(a, v2); mem.free(a, bad); return err; };
    #expect(cont.starts_with("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\n") and cont.ends_with("PUT /p ok")) catch |err| { mem.free(a, cont); mem.free(a, old); mem.free(a, huge); big.deinit(a); mem.free(a, v2); mem.free(a, bad); return err; };
    mem.free(a, cont);
    mem.free(a, old);
    mem.free(a, huge);
    big.deinit(a);
    mem.free(a, v2);
    mem.free(a, bad);
}

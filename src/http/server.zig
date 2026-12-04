//! HTTP 服务器：在 std.http.Server（一个连接上的 HTTP/1.1 协议）外面加连接循环、限额和停机。
//! 用户 2026-12-03 定：std.http.Server + std.Io，不加依赖。写在 std.Io 上：现在每个连接是 Threaded 的一个线程，
//! 以后换 zio / Evented 就是协程。HTTPS 由前面的反向代理做（std 只有 TLS 客户端）。
//!
//!     var listener = try addr.listen(io, .{ .reuse_address = true });
//!     var serving = try io.concurrent(http.serve, .{ io, gpa, &listener, Api.handler(&app), .{} });
//!     ...
//!     serving.cancel(io);   // 停机：不再 accept；空闲的连接立刻关，正在处理的请求写完响应再关

const std = @import("std");
const Diag = @import("../orm/sql.zig").Diag;
const response = @import("response.zig");
const Response = response.Response;

const log = std.log.scoped(.http);

/// 一个请求。字符串都在 arena 里，响应写完以后释放（同一个连接上的下一个请求重用这块内存）。
pub const Request = struct {
    arena: std.mem.Allocator,
    method: std.http.Method,
    /// 路径（没解码；路由按段解码）
    path: []const u8,
    /// 查询串（不含 `?`，没解码）
    query: []const u8 = "",
    headers: []const std.http.Header = &.{},
    body: []const u8 = "",
    /// 请求不对的原因：写进来的会成为错误响应的 detail（`table(…, &req.diag)`、`sortBy`、提取器都往这里写）
    diag: Diag = .{},

    /// 不经网络造一个请求（测试用）：target 是 `/path?query`
    pub fn init(arena: std.mem.Allocator, method: std.http.Method, target: []const u8, body: []const u8) Request {
        const q = std.mem.findScalar(u8, target, '?');
        return .{
            .arena = arena,
            .method = method,
            .path = if (q) |i| target[0..i] else target,
            .query = if (q) |i| target[i + 1 ..] else "",
            .body = body,
        };
    }

    /// 请求头（名字不分大小写）
    pub fn header(r: *const Request, name: []const u8) ?[]const u8 {
        for (r.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }
};

/// 处理请求的东西（Router 的 `handler(&app)` 给出）。类型擦除：服务器和连接循环不是泛型，能直接交给 io.concurrent；
/// 每个请求多一次间接调用。
pub const Handler = struct {
    ptr: *anyopaque,
    call: *const fn (ptr: *anyopaque, req: *Request) Response,

    pub fn handle(h: Handler, req: *Request) Response {
        return h.call(h.ptr, req);
    }
};

pub const Options = struct {
    /// 请求行加请求头的上限（也是每个连接的读缓冲大小）；超了回 431
    max_head: usize = 8 << 10,
    /// 请求体的上限；超了回 413
    max_body: usize = 1 << 20,
    /// 一个连接上最多处理多少个请求（keep-alive），到了就关
    max_requests: u32 = 1000,
    /// 同时处理的连接数上限；满了时不再 accept，新连接在内核的队列里等
    max_connections: usize = 256,
};

/// 接收连接、处理请求，直到被取消。
/// 停机（取消）时：不再 accept；等请求头的空闲连接立刻关掉；正在处理的请求有取消保护，写完响应再关。
pub fn serve(io: std.Io, gpa: std.mem.Allocator, listener: *std.Io.net.Server, handler: Handler, options: Options) void {
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    var slots: std.Io.Semaphore = .{ .permits = options.max_connections };
    while (true) {
        slots.wait(io) catch return;
        const stream = listener.accept(io) catch |err| {
            slots.post(io);
            if (err == error.Canceled) return;
            log.warn("accept: {t}", .{err});
            continue;
        };
        group.concurrent(io, connection, .{ io, gpa, stream, handler, options, &slots }) catch |err| {
            log.warn("no thread for a connection: {t}", .{err});
            stream.close(io);
            slots.post(io);
        };
    }
}

/// 一个连接：同一个连接上的请求一个接一个处理；keep-alive 到头、对方关闭、出错或停机时结束
fn connection(io: std.Io, gpa: std.mem.Allocator, stream: std.Io.net.Stream, handler: Handler, options: Options, slots: *std.Io.Semaphore) void {
    defer slots.post(io);
    defer stream.close(io);
    const read_buf = gpa.alloc(u8, options.max_head) catch return;
    defer gpa.free(read_buf);
    var write_buf: [16 << 10]u8 = undefined;
    var reader = stream.reader(io, read_buf);
    var writer = stream.writer(io, &write_buf);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var served: u32 = 0;
    while (served < options.max_requests) : (served += 1) {
        var raw = server.receiveHead() catch |err| {
            if (err == error.HttpHeadersOversize) plain(&server, .request_header_fields_too_large);
            return;
        };
        // 从这里到写完响应不接受取消（停机时让在跑的请求做完），取消在下一次等请求头时生效
        const protect = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protect);
        _ = arena_state.reset(.retain_capacity);
        const keep_alive = raw.head.keep_alive and served + 1 < options.max_requests;
        const done = exchange(&raw, arena_state.allocator(), handler, options, keep_alive) catch return;
        if (!done or !keep_alive) return;
    }
}

/// 读请求、交给 handler、写响应。返回 false：这个连接不能再用（请求体太大等）
fn exchange(raw: *std.http.Server.Request, arena: std.mem.Allocator, handler: Handler, options: Options, keep_alive: bool) !bool {
    // 请求头里的字符串在开始读请求体时失效，先复制
    const target = try arena.dupe(u8, raw.head.target);
    var headers: std.ArrayList(std.http.Header) = .empty;
    var it = raw.iterateHeaders();
    while (it.next()) |h| try headers.append(arena, .{ .name = try arena.dupe(u8, h.name), .value = try arena.dupe(u8, h.value) });
    var req = Request.init(arena, raw.head.method, target, "");
    req.headers = headers.items;

    if ((raw.head.content_length orelse 0) > options.max_body) {
        try send(raw, response.problem(arena, .payload_too_large, null), false);
        return false;
    }
    if (raw.head.content_length != null or raw.head.transfer_encoding == .chunked) {
        var body_buf: [4096]u8 = undefined;
        const body = raw.readerExpectContinue(&body_buf) catch return false;
        req.body = body.allocRemaining(arena, .limited(options.max_body)) catch |err| switch (err) {
            error.StreamTooLong => {
                try send(raw, response.problem(arena, .payload_too_large, null), false);
                return false;
            },
            else => return false,
        };
    }
    try send(raw, handler.handle(&req), keep_alive);
    return true;
}

fn send(raw: *std.http.Server.Request, res: Response, keep_alive: bool) !void {
    var extra: [16]std.http.Header = undefined;
    var n: usize = 0;
    if (res.content_type.len > 0) {
        extra[0] = .{ .name = "content-type", .value = res.content_type };
        n = 1;
    }
    for (res.headers) |h| {
        // std 只在安全构建里断言响应头里没有换行；这里一律检查（响应头注入）
        if (!response.validHeader(h) or n == extra.len) return sendBroken(raw);
        extra[n] = h;
        n += 1;
    }
    try raw.respond(res.body, .{ .status = res.status, .keep_alive = keep_alive, .extra_headers = extra[0..n] });
}

fn sendBroken(raw: *std.http.Server.Request) !void {
    log.err("response has an invalid header (CR / LF in it, or more than 15 headers)", .{});
    try raw.respond("", .{ .status = .internal_server_error, .keep_alive = false });
}

/// 还没有 Request 时的错误响应（请求头太大）：直接写状态行，写完关连接
fn plain(server: *std.http.Server, status: std.http.Status) void {
    server.out.print("HTTP/1.1 {d} {s}\r\nconnection: close\r\ncontent-length: 0\r\n\r\n", .{ @intFromEnum(status), status.phrase() orelse "" }) catch return;
    server.out.flush() catch {};
}

// ───────── 测试 ─────────

/// 回显方法、路径和请求体长度
const Echo = struct {
    fn handle(_: *anyopaque, req: *Request) Response {
        const body = req.arena.print("{t} {s} {d}", .{ req.method, req.path, req.body.len }) catch "";
        return .{ .content_type = "text/plain", .body = body };
    }
};

fn roundTrip(io: std.Io, stream: std.Io.net.Stream, request: []const u8, buf: []u8) ![]const u8 {
    var wbuf: [256]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll(request);
    try w.interface.flush();
    var r = stream.reader(io, buf);
    // 读到响应体结束：这里的响应都带 content-length
    var head_end: usize = 0;
    while (std.mem.find(u8, r.interface.buffered(), "\r\n\r\n") == null) try r.interface.fillMore();
    head_end = std.mem.find(u8, r.interface.buffered(), "\r\n\r\n").? + 4;
    const head = r.interface.buffered()[0..head_end];
    const cl_at = std.ascii.findIgnoreCase(head, "content-length: ").? + "content-length: ".len;
    const cl = try std.fmt.parseInt(usize, head[cl_at..std.mem.findScalarPos(u8, head, cl_at, '\r').?], 10);
    while (r.interface.buffered().len < head_end + cl) try r.interface.fillMore();
    return r.interface.buffered()[0 .. head_end + cl];
}

test "服务器：同一个连接上连续两个请求（keep-alive）、请求体超限 413、取消时停下" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var listener = try (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    var dummy: u8 = 0;
    var serving = try io.concurrent(serve, .{ io, gpa, &listener, Handler{ .ptr = &dummy, .call = Echo.handle }, .{ .max_body = 16 } });

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var buf1: [1024]u8 = undefined;
    var res = try roundTrip(io, stream, "POST /a HTTP/1.1\r\nhost: x\r\ncontent-length: 5\r\n\r\nhello", &buf1);
    try std.testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, res, "\r\n\r\nPOST /a 5"));
    var buf2: [1024]u8 = undefined;
    res = try roundTrip(io, stream, "GET /b?x=1 HTTP/1.1\r\nhost: x\r\n\r\n", &buf2);
    try std.testing.expect(std.mem.endsWith(u8, res, "\r\n\r\nGET /b 0"));

    const big = try addr.connect(io, .{ .mode = .stream });
    defer big.close(io);
    var buf3: [1024]u8 = undefined;
    res = try roundTrip(io, big, "POST /c HTTP/1.1\r\nhost: x\r\ncontent-length: 100\r\n\r\n", &buf3);
    try std.testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 413 Payload Too Large\r\n"));

    // 停机：不再 accept，空闲的连接（上面第一个）被关掉，serve 返回
    serving.cancel(io);
}

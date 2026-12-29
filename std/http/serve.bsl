//*
开一个 HTTP 服务：监听一个地址，一个连接一个协程（事件循环上），每个请求叫一次 handle。

    try http.serve(.{ .port = 8080 }, |req| => switch (req.path()) {
        "/" => req.respond_text(200, "hello"),
        "/items" => req.respond_json(200, items),
        else => req.respond_text(404, "not found"),
    });

路径里带着东西的用 req.matches：

    try http.serve(.{}, |req| => {
        if (req.matches(.get, "/todos")) |_| return req.respond_json(200, todos.items);
        if (req.matches(.delete, "/todos/:id")) |p| return remove(req, p["id"]);
        return req.respond_text(404, "not found");
    });

一个请求用的内存在 req.arena 里要，处理完一起收回（查询、正文的 JSON 默认就放在那里），不用自己还：

    fn create(app: *App, req: *http.Request) !void {
        const body = try req.read_json(struct { name: []const u8 });           // 要留下的：mem.dupe(app.a, u8, body.name)
        const page = req.query_int("page", u32) ?? 1;
        const id = p.int("id", i64) ?? return req.respond_text(400, "not a number");
        return req.respond(204);
    }

自己定的：
- 连上了不说话的 75 秒断开，读写停住的 60 秒（.limits = .{ .idle = …, .stall = … }，null 是不限）。
- 默认只听本机（127.0.0.1）；给别的机器用写 .host = "0.0.0.0"。
- 都在叫 serve 的这个线程上跑：handle 里等 IO 的用 req.fs（让出给别的连接）；算得久的交给任务池，不然别的连接跟着等。
- 请求的 JSON 写错、正文太大（read_json 抛出来的）：回 400（正文说是哪个字段、哪一行）、413，不算服务出错。
- handle 返回别的错误：还没回的回 500，往标准错误记一行（.on_error 换成自己的）；连接断了这种不记。
- 一直跑到出错。要停的自己起事件循环，在一个 Group 里跑 serve_on，取消那个 Group。
要自己管连接的用 Server（server.bsl）。
*//

import std.io;
import std.core.mem;
import std.core.fmt;
import std.core.time;
import .server.{Options, Request, Server};
import .head.{method_name};

pub const ServeOptions = struct {
    host: []const u8 = "localhost", // 只有这台机器连得上（127.0.0.1 和 ::1 都听）；别的机器也要连的写 "0.0.0.0"
    port: u16 = 8080, // 0 是系统挑一个空着的：on_listen 说是几号
    limits: Options = .{},
    on_listen: ?Fn(u16) void = null,
    on_error: ?Fn(*Request, anyerror) void = null
};

/// 听着，一直跑到出错（地址被占着：error.address_in_use）
@also_called("listen", "listen_and_serve", "create_server", "start_server", "run", "start")
pub fn serve(opts: ServeOptions, handle: Fn(*Request) !void) !void {
    const a = mem.c_allocator();
    var ev = try io.Evented.init(a, .{});
    defer ev.deinit();
    return ev.run(listen, .{ ev.io(), a, opts, handle });
}

fn listen(fs: io.Io, a: mem.Allocator, opts: ServeOptions, handle: Fn(*Request) !void) !void {
    const l = try io.TcpListener.listen(fs, try address_of(fs, a, opts.host, opts.port));
    defer l.close(fs);
    const port = try l.port();
    // localhost 在 Windows 上先试 ::1，那边没人听时要等两秒才换 127.0.0.1：两边都听。没有 IPv6 的、那边被占着的就算了
    var both = io.Group.init(fs, a);
    defer {
        both.cancel();
        both.wait();
    }
    if (opts.host == "localhost") {
        var six = io.Address.parse("::1").!;
        six.port = port;
        if (io.TcpListener.listen(fs, six)) |x| {
            both.spawn(serve_beside, .{ fs, a, x, opts, handle }) catch x.close(fs);
        } else |_| {}
    }
    if (opts.on_listen) |f| f(port);
    return serve_on(fs, a, l, opts, handle);
}

fn serve_beside(
    fs: io.Io, a: mem.Allocator, l: io.TcpListener, opts: ServeOptions, handle: Fn(*Request) !void
) void {
    defer l.close(fs);
    serve_on(fs, a, l, opts, handle) catch {};
}

// 听哪个地址：IP 直接用；名字（localhost）查，有 IPv4 的先用它——localhost 常常先给 ::1，连 127.0.0.1 的就连不上
fn address_of(fs: io.Io, a: mem.Allocator, host: []const u8, port: u16) !io.Address {
    if (io.Address.parse(host)) |ip| {
        var addr = ip;
        addr.port = port;
        return addr;
    }
    const all = try io.lookup(fs, a, host, port);
    defer mem.free(a, all);
    for x in all { if (!x.v6) return x; }
    return if (all.len != 0) all[0] else error.address_not_available;
}

/// 在现成的 Io 上、现成的监听上服务，到取消或者出错；返回以前等开着的连接都退出
pub fn serve_on(
    fs: io.Io, a: mem.Allocator, listener: io.TcpListener, opts: ServeOptions, handle: Fn(*Request) !void
) !void {
    var conns = io.Group.init(fs, a);
    defer {
        conns.cancel();
        conns.wait();
    }
    while (true) {
        const s = try listener.accept(fs);
        conns.spawn(serve_conn, .{ fs, a, s, opts, handle }) catch s.close(fs); // 起不了（内存不够）：这一个不接，别的照常
    }
}

fn serve_conn(
    fs: io.Io, a: mem.Allocator, sock: io.TcpStream, opts: ServeOptions, handle: Fn(*Request) !void
) void {
    defer sock.close(fs);
    var conn = io.stream(sock, fs);
    defer linger(&conn); // 在 srv.deinit 之后
    var srv = Server.init(a, conn.reader(), conn.writer(), opts.limits);
    defer srv.deinit();
    srv.fs = fs;
    srv.conn = &conn;
    while (srv.next() catch null) |req| {
        handle(req) catch |e| {
            var text: [200]u8 = undefined;
            const why = text[0..bs_error_said(&text, text.len)]; // 哪个文件、数据库的说明：别的错误出来以前先抄下
            if (e in .{ error.write_failed, error.read_failed, error.canceled, error.connection_reset }) return;
            if (told_client(req, e)) continue; // 请求不对，不是服务出了错：不记
            if (opts.on_error) |f| f(req, e)
            else io.eprintln($"{method_name(req.head.method)} {req.head.target}: error.{e}{if (why.len != 0) ": " else ""}{why}");
            if (!req.responded) req.respond_text(500, "internal server error\n") catch return;
        };
    }
}

// 慢慢关：不读完对面发来的就关，系统会给对面发 RST，它连已经到了的响应都读不出来（传大文件时回的 413、502 变成“连接被重置”）。
// 先说这头写完了，再把来的读掉：最多一秒、一兆——平常对面早就没话了，读到的是结束，马上就完
fn linger(conn: *io.Stream(io.TcpStream)) void {
    if (conn.failure != null) return; // 断了、到时间了、取消了
    conn.s.finish_writing();
    conn.deadline = .{ .ns = time.Instant.now().ns + 1_000_000_000 };
    var buf: [4096]u8 = undefined;
    for _ in [0 as u32 .. 256) { if ((conn.read(&buf) catch 0) == 0) return; }
}

extern fn bs_error_said(out: [*]u8, room: usize) usize; // std.diag 的 error_said（http 在它下面，不依赖它）

// 客户端给的东西不对（JSON 写错、正文太大）：回 400 / 413、说清楚。不是这种的、已经回了的给 false
fn told_client(req: *Request, e: anyerror) bool {
    if (req.responded) return false;
    if (e == error.body_too_large) {
        req.respond_text(413, "the body is too large\n") catch return true;
        return true;
    }
    const w = if (e == error.bad_request) req.wrong ?? return false else return false;
    var buf: [320]u8 = undefined;
    const why = fmt.buf_print(
        &buf, $"bad JSON: {w.err} {&w.at}\n"
    ) catch "bad JSON\n";
    req.respond_text(400, why) catch return true;
    return true;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import .client.{Client, Response};
import .head.{Header};

test const Item = struct { id: u32, name: []const u8 };

test fn echo(req: *Request) !void {
    const a = testing.allocator();
    const x = try req.read_json(Item, a, 1024); // 要留下的字放到自己的地方
    defer mem.free(a, x.name);
    return req.respond_json(201, x);
}

test fn find(req: *Request) !void {
    const q = req.query("q") ?? return req.respond_text(200, "none");
    return req.respond_text(200, fmt.alloc_print(req.arena, $"{q}{req.query_int("n", u8) ?? 0}"));
}

test fn answer(req: *Request) !void {
    return switch (req.path()) {
        "/" => req.respond_text(200, "hello"),
        "/items" => req.respond_json(200, [_]Item{ .{ .id = 1, .name = "p\"n" }, .{ .id = 2, .name = "ink" } }),
        "/echo" => echo(req),
        "/find" => find(req),
        "/bad" => error.oops,
        else => req.respond_html(404, "<p>no</p>"),
    };
}

test fn serving(fs: io.Io, a: mem.Allocator, l: io.TcpListener, oops: *u32) void {
    serve_on(fs, a, l, .{ .on_error = |_, e| => { if (e == error.oops) oops.* += 1; } }, answer) catch {}; // 取消了：error.canceled
}

test fn exercise(fs: io.Io, a: mem.Allocator) !void {
    const l = try io.TcpListener.listen(fs, io.Address.parse("127.0.0.1:0").!);
    defer l.close(fs);
    var oops: u32 = 0;
    var g = io.Group.init(fs, a);
    try g.spawn(serving, .{ fs, a, l, &oops });
    defer {
        g.cancel();
        g.wait();
    }
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const root = fmt.alloc_print(al, $"http://127.0.0.1:{try l.port()}");
    const c = Client{ .io = fs, .a = al };
    const get: Fn([]const u8) ![]u8 = |path| => c.get(fmt.alloc_print(al, $"{root}{path}"), 4096);
    try #expect(try get("/") == "hello" and try get("/?x=1") == "hello" and try get("/none") == "<p>no</p>");
    try #expect(try get("/items") == "[{\"id\":1,\"name\":\"p\\\"n\"},{\"id\":2,\"name\":\"ink\"}]");
    try #expect(try get("/find?a=1&q=a%20b%2Bc+d") == "a b+c d0" and try get("/find?a=1") == "none");
    try #expect(try get("/find?q=x&n=7") == "x7" and try get("/find?q=x&n=700") == "x0");
    try #expect(try get("/bad") == "internal server error\n" and oops == 1);
    const r = try c.fetch(fmt.alloc_print(al, $"{root}/echo"), .{
        .method = .post,
        .body = "{\"id\":7,\"name\":\"x\"}"
    });
    defer r.deinit();
    try #expect(r.head.status == 201 and try r.read_all(al, 100) == "{\"id\":7,\"name\":\"x\"}");
    const bad = try c.fetch(fmt.alloc_print(al, $"{root}/echo"), .{ .method = .post, .body = "{\"id\":7}" });
    defer bad.deinit();
    try #expect(bad.head.status == 400);
    try #expect(try bad.read_all(al, 100) == "bad JSON: missing_field at $.name (line 1, column 9)\n" and oops == 1);
}

test "serve：一个连接一个协程；路径、查询、JSON 进出；处理函数出错回 500、接着服务；取消就停" {
    const a = testing.allocator();
    var ev = try io.Evented.init(a, .{});
    defer ev.deinit();
    try ev.run(exercise, .{ ev.io(), a });
}

// 和 serve 走同一条路（它自己停不了：一直听到出错）
test fn whole(fs: io.Io, a: mem.Allocator, host: []const u8) !void {
    var port: u16 = 0;
    var g = io.Group.init(fs, a);
    defer {
        g.cancel();
        g.wait();
    }
    try g.spawn(|f: io.Io, al: mem.Allocator, opts: ServeOptions| => { listen(f, al, opts, answer) catch {}; }, .{
        fs, a, ServeOptions{ .host, .port = 0, .on_listen = |p| => { port = p; } }
    });
    while (port == 0) try fs.sleep(.from_ms(1));
    const c = Client{ .io = fs, .a };
    const got = try c.get(fmt.alloc_print(a, $"http://127.0.0.1:{port}/"), 100);
    defer mem.free(a, got);
    try #expect(got == "hello");
    if (host != "localhost") return;
    const six = c.get(fmt.alloc_print(a, $"http://[::1]:{port}/"), 100) catch return; // 机器上关了 IPv6 的不算
    defer mem.free(a, six);
    try #expect(six == "hello");
}

test "serve：照默认的地址听得起来；host 写名字也行" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    var ev = try io.Evented.init(testing.allocator(), .{});
    defer ev.deinit();
    for host in [_][]const u8{ (ServeOptions{}).host, "0.0.0.0", "localhost" } {
        try ev.run(whole, .{ ev.io(), arena.allocator(), host });
    }
}

test fn files(req: *Request) !void {
    if (req.path() == "/events") {
        const ev = try req.respond_events();
        try ev.send("one");
        try ev.send("two\nlines", "note");
        return;
    }
    return req.respond_dir("basalt-out/http-files");
}

test fn browse(fs: io.Io, a: mem.Allocator) !void {
    const l = try io.TcpListener.listen(fs, io.Address.parse("127.0.0.1:0").!);
    defer l.close(fs);
    var g = io.Group.init(fs, a);
    defer {
        g.cancel();
        g.wait();
    }
    try g.spawn(|f: io.Io, al: mem.Allocator, x: io.TcpListener| => { serve_on(f, al, x, .{}, files) catch {}; }, .{
        fs, a, l
    });
    const root = fmt.alloc_print(a, $"http://127.0.0.1:{try l.port()}");
    const c = Client{ .io = fs, .a };
    const ask: Fn([]const u8, []const Header) !*Response = |url, headers| =>
        c.fetch(fmt.alloc_print(a, $"{root}{url}"), .{ .headers });
    // 类型、ETag、没变是 304
    const page = try ask("/a%20b.html", &.{});
    defer page.deinit();
    try #expect(page.head.status == 200 and page.head.get("content-type") == "text/html; charset=utf-8");
    try #expect(try page.read_all(a, 100) == "<p>hi</p>");
    const again = try ask("/a%20b.html", &.{.{ .name = "If-None-Match", .value = page.head.get("etag").! }});
    defer again.deinit();
    try #expect(again.head.status == 304);
    // 一段；要到文件外面去的
    const part = try ask("/big.bin", &.{.{ .name = "Range", .value = "bytes=100000-100003" }});
    defer part.deinit();
    try #expect(part.head.status == 206 and part.head.get("content-range") == "bytes 100000-100003/200000");
    try #expect(try part.read_all(a, 100) == "abcd");
    const far = try ask("/big.bin", &.{.{ .name = "Range", .value = "bytes=200000-" }});
    defer far.deinit();
    try #expect(far.head.status == 416);
    const all = try ask("/big.bin", &.{});
    defer all.deinit();
    try #expect((try all.read_all(a, 1 << 20)).len == 200000);
    // 文件夹给 index.html；少了末尾的 / 的换过去；没有的、想跑出去的 404
    try #expect(try c.get(fmt.alloc_print(a, $"{root}/sub/"), 100) == "index");
    const moved = try c.fetch(fmt.alloc_print(a, $"{root}/sub"), .{ .max_redirects = 0 });
    defer moved.deinit();
    try #expect(moved.head.status == 301 and moved.head.get("location") == "/sub/");
    for url in [_][]const u8{ "/nope", "/../serve.bsl", "/%2e%2e/x", "/sub/nope/" } {
        const r = try ask(url, &.{});
        defer r.deinit();
        try #expect(r.head.status == 404);
    }
    const ev = try ask("/events", &.{});
    defer ev.deinit();
    try #expect(ev.head.get("content-type") == "text/event-stream");
    try #expect(try ev.read_all(a, 1000) == "data: one\n\nevent: note\ndata: two\ndata: lines\n\n");
}

test "静态文件和 SSE：类型、ETag、Range、文件夹、跑不到外面去" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const fs = io.blocking();
    try fs.make_path("basalt-out/http-files/sub");
    defer fs.delete_tree(a, "basalt-out/http-files") catch {};
    try io.write_file(fs, "basalt-out/http-files/a b.html", "<p>hi</p>");
    try io.write_file(fs, "basalt-out/http-files/sub/index.html", "index");
    const big = mem.alloc(a, u8, 200000);
    for *x, i in big, [0..) { x.* = 'a' + (i % 100000 % 26) as u8; }
    try io.write_file(fs, "basalt-out/http-files/big.bin", big);
    var ev = try io.Evented.init(testing.allocator(), .{});
    defer ev.deinit();
    try ev.run(browse, .{ ev.io(), a });
}

test fn quiet_ones(fs: io.Io, a: mem.Allocator) !void {
    const l = try io.TcpListener.listen(fs, io.Address.localhost(0));
    defer l.close(fs);
    var g = io.Group.init(fs, a);
    try g.spawn(serving_briefly, .{ fs, a, l });
    defer {
        g.cancel();
        g.wait();
    }
    const to = io.Address.localhost(try l.port());
    var buf: [512]u8 = undefined;
    const silent = try io.TcpStream.connect(fs, to);
    defer silent.close(fs);
    const half = try io.TcpStream.connect(fs, to);
    defer half.close(fs);
    try half.write_all(fs, "GET / HTTP/1.1\r\nHo");
    const body = try io.TcpStream.connect(fs, to); // 头到齐了，正文只来一半
    defer body.close(fs);
    try body.write_all(fs, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 20\r\n\r\n{\"id\"");
    for s in .{ silent, half, body } { try #expect(try s.read_within(fs, &buf, .from_secs(10)) == 0); }
}

test fn serving_briefly(fs: io.Io, a: mem.Allocator, l: io.TcpListener) void {
    const limits = Options{ .idle = .from_ms(80), .stall = .from_ms(40) };
    serve_on(fs, a, l, .{ .limits, .on_error = |_, _| => {} }, answer) catch {};
}

test "serve：连上了不说话的、头只送一半的、正文停住的，到时间就断开" {
    const a = testing.allocator();
    var ev = try io.Evented.init(a, .{});
    defer ev.deinit();
    try ev.run(quiet_ones, .{ ev.io(), a });
}

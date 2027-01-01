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
- https 写 .tls = &id（tls.Identity）；http 跳到 https 的，另起一个 serve 回 req.redirect。
- 默认只听本机（127.0.0.1）；给别的机器用写 .host = "0.0.0.0"。
- 都在叫 serve 的这个线程上跑：handle 里等 IO 的用 req.fs（让出给别的连接）；算得久的交给任务池，不然别的连接跟着等。
- 请求的 JSON、表单写错，正文太大（read_json、read_form 抛出来的）：回 400（正文说是哪个字段、哪一行）、413，不算服务出错。
- handle 返回别的错误：还没回的回 500，往标准错误记一行（.on_error 换成自己的）；连接断了这种不记。
- 一直跑到出错。上线的写 .stop = .asked：按了 Ctrl+C、被 kill 时不再接新的，空着的连接马上关，正在处理的最多再给 .grace
  （10 秒）说完，然后正常返回；WebSocket 这种自己不会完的在 .on_stop 里叫它们收尾，处理函数里看 req.stopping()。
  随时要停的在一个 Group 里跑它，取消那个 Group（已经在事件循环里时用那个循环，同 io.serve）。
要自己管连接的用 Server（server.bsl）。
*//

import std.io;
import std.core.mem;
import std.core.fmt;
import std.core.time;
import std.tls;
import .server.{Options, Request, Server};
import .head.{method_name};

pub const ServeOptions = struct {
    host: []const u8 = "localhost", // 只有这台机器连得上（127.0.0.1 和 ::1 都听）；别的机器也要连的写 "0.0.0.0"
    port: u16 = 8080, // 0 是系统挑一个空着的：on_listen 说是几号
    limits: Options = .{},
    on_listen: ?Fn(u16) void = null,
    on_error: ?Fn(*Request, anyerror) void = null,
    /// 什么时候体面地停（.asked：Ctrl+C、kill；.{ .event = &e }：自己 set），正在处理的给多久，开始停时叫一次什么
    stop: io.Stop = .never,
    grace: time.Duration = comptime .from_secs(10),
    on_stop: ?Fn() void = null,
    /// 给了就是 https：证书和私钥（tls.Identity.load(fs, a, "fullchain.pem", "privkey.pem")）。证书续了要重新起
    @also_called("https", "ssl", "certificate", "cert") tls: ?*const tls.Identity = null
};

/// 听着，一直跑到出错（地址被占着：error.address_in_use）
@also_called(
    "listen", "listen_and_serve", "create_server", "start_server", "run", "start", "Router", "App", "HttpServer"
)
pub fn serve(opts: ServeOptions, handle: Fn(*Request) !void) !void {
    return io.serve(
        under(opts),
        |conn| => talk(conn, mem.c_allocator(), &opts, handle)
    );
}

/// 在现成的 Io 上、现成的监听上服务，到取消或者出错；返回以前等开着的连接都退出
pub fn serve_on(
    fs: io.Io, a: mem.Allocator, listener: io.TcpListener, opts: ServeOptions, handle: Fn(*Request) !void
) !void {
    return io.serve_on(fs, a, listener, under(opts), |conn| => talk(conn, a, &opts, handle));
}

// 交给 io.serve 的那几样
fn under(o: ServeOptions) io.ServeOptions {
    return .{
        .host = o.host,
        .port = o.port,
        .on_listen = o.on_listen,
        .stop = o.stop,
        .grace = o.grace,
        .on_stop = o.on_stop
    };
}

// 一个连接上一个个请求地说，到对面走了为止（慢慢关、接连接、起协程是 io.serve_on 的事）
fn talk(conn: *io.Connection, a: mem.Allocator, opts: *const ServeOptions, handle: Fn(*Request) !void) void {
    var safe: ?tls.Conn = null;
    defer if (safe) |*t| t.deinit();
    if (opts.tls) |id| {
        conn.idle = true; // 握手说到一半：服务要停就断开
        conn.deadline = time.Instant.now() + time.Duration.from_secs(10); // 连上了不握手的不能一直占着
        safe = tls.Conn.accept(a, conn.reader(), conn.writer(), .{
            .cert_chain = id.chain, .key = id.key, .alpn = &.{"http/1.1"}
        }) catch return; // 扫端口的、拿 http 来连的、不信这张证书的
        conn.deadline = null;
    }
    defer if (safe) |*t| t.close();
    var srv = Server.init(
        a, if (safe) |*t| t.reader() else conn.reader(), if (safe) |*t| t.writer() else conn.writer(), opts.limits
    );
    defer srv.deinit();
    srv.fs = conn.io;
    srv.conn = conn;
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

extern fn bs_error_said(out: [*]u8, room: usize) usize; // std.diag 的 error_said（http 在它下面，不依赖它）

// 客户端给的东西不对（JSON 写错、正文太大）：回 400 / 413、说清楚。不是这种的、已经回了的给 false
fn told_client(req: *Request, e: anyerror) bool {
    if (req.responded) return false;
    if (e == error.body_too_large) {
        req.respond_text(413, "the body is too large\n") catch return true;
        return true;
    }
    if (e in .{ error.bad_multipart, error.too_many_fields }) { // 一段段地读表单，读到一半才发现
        req.respond_text(400, "the form is broken\n") catch return true;
        return true;
    }
    if (e != error.bad_request) return false;
    if (req.unread.len == 0) return false;
    req.respond_text(400, req.text($"{req.unread}\n")) catch return true;
    return true;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import .client.{Client, Response};
import std.core.base64;
import .forms.{Upload};
import .websocket.{WebSocket};
import std.core.collections.{List};
import .head.{Header};

test const Item = struct { id: u32, name: []const u8 };

test fn echo(req: *Request) !void {
    const a = testing.allocator();
    const x = try req.read_json(Item, a, 1024); // 要留下的字放到自己的地方
    defer mem.free(a, x.name);
    return req.respond_json(201, x);
}

test fn find(req: *Request) !void {
    const q = req.query("q") ?? return req.respond_text(200, if (req.query_text() == "") "none" else req.query_text());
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
    defer g.deinit();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const root = fmt.alloc_print(al, $"http://127.0.0.1:{try l.port()}");
    const c = Client{ .io = fs, .a = al };
    const get: Fn([]const u8) ![]u8 = |path| => c.get(fmt.alloc_print(al, $"{root}{path}"), 4096);
    try #expect(try get("/") == "hello" and try get("/?x=1") == "hello" and try get("/none") == "<p>no</p>");
    try #expect(try get("/items") == "[{\"id\":1,\"name\":\"p\\\"n\"},{\"id\":2,\"name\":\"ink\"}]");
    try #expect(try get("/find?a=1&q=a%20b%2Bc+d") == "a b+c d0"
        and try get("/find?a=1") == "a=1"
        and try get("/find") == "none");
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

// 在现成的循环里跑 serve，收组的时候停
test fn whole(fs: io.Io, a: mem.Allocator, host: []const u8) !void {
    var port: u16 = 0;
    var g = io.Group.init(fs, a);
    defer g.deinit();
    try g.spawn(|opts: ServeOptions| => { serve(opts, answer) catch {}; }, .{
        ServeOptions{ .host, .port = 0, .on_listen = |p| => { port = p; } }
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
    defer g.deinit();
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
    defer g.deinit();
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

test "serve 体面地停：正在处理的说完，空着的连接马上断，WebSocket 由 on_stop 收尾；到了 grace 还没完的断开" {
    try io.run(|fs| => {
        const a = testing.allocator();
        for *too_long in [_]bool{ false, true } {
            const l = try io.TcpListener.listen(fs, .localhost(0));
            defer l.close(fs);
            const root = fmt.alloc_print(a, $"127.0.0.1:{try l.port()}");
            defer mem.free(a, root);
            var stop = io.Event{};
            var farewell = io.Event{};
            var g = io.Group.init(fs, a);
            defer g.deinit();
            try g.spawn(|| => serve_on(fs, a, l, .{
                .stop = .{ .event = &stop },
                .grace = .from_ms(if (too_long.*) 40 else 5000),
                .on_stop = || => farewell.set(fs)
            }, |req| => {
                if (req.path() == "/chat") {
                    var ws = try req.websocket();
                    defer ws.deinit();
                    try farewell.wait(fs);
                    try ws.send_text(if (req.stopping()) "bye" else "?");
                    return ws.close(1001, "going away");
                }
                try fs.sleep(.from_ms(if (too_long.*) 60_000 else 60));
                return req.respond_text(200, "done");
            }));
            const c = Client{ .io = fs, .a };
            const idle = try io.TcpStream.connect(fs, .localhost(try l.port())); // 连着不说话
            defer idle.close(fs);
            var got: ?bool = null;
            var asking = io.Group.init(fs, a);
            defer asking.deinit();
            try asking.spawn(|| => {
                const url = fmt.alloc_print(a, $"http://{root}/slow");
                defer mem.free(a, url);
                const text = c.get(url, 100) catch { got = false; return; };
                defer mem.free(a, text);
                got = text == "done";
            });
            const chat = fmt.alloc_print(a, $"ws://{root}/chat");
            defer mem.free(a, chat);
            var ws = try c.websocket(chat, .{});
            defer ws.deinit();
            try fs.sleep(.from_ms(20)); // 那个慢的已经在处理
            const began = time.Instant.now();
            stop.set(fs);
            const said = (try ws.receive()) ?? return error.no_farewell;
            defer said.deinit();
            try #expect(said.data == "bye");
            try #expect(try ws.receive() == null);
            var byte: [1]u8 = undefined;
            try #expect((idle.read(fs, &byte) catch 0) == 0 and began.elapsed().ms() < 1000);
            try g.join(); // 正常返回，不是错误
            try asking.join();
            try #expect(got == !too_long.* and began.elapsed().ms() < 3000);
        }
    });
}

test "表单、查询、cookie、跳转：写进去、带回来；缺了的、读不成的回 400 说是哪一个；传上来的文件原样，大的边收边写盘" {
    try io.run(|fs| => {
        const a = testing.allocator();
        var tmp = try io.TempDir.create(a, "http-form");
        defer tmp.deinit();
        const spool = tmp.file(a, "up.bin");
        defer mem.free(a, spool);
        const l = try io.TcpListener.listen(fs, .localhost(0));
        defer l.close(fs);
        var g = io.Group.init(fs, a);
        defer g.deinit();
        try g.spawn(|| => { serve_on(fs, a, l, .{}, |req| => {
            try req.add_header("X-Site", "yes");
            switch (req.path()) {
                "/enter" => {
                    const f = try req.read_form(struct { name: []const u8, age: ?u8, keep: bool });
                    try req.set_cookie(.{ .name = "who", .value = f.name });
                    return req.redirect(req.text($"/me?age={f.age ?? 0}&keep={f.keep}"));
                },
                "/me" => {
                    const q = try req.read_query(struct { age: u8, keep: bool = false });
                    return req.respond_text(200, req.text($"{req.cookie("who") ?? "?"} {q.age} {q.keep}"));
                },
                "/big" => {
                    var parts = try req.read_parts();
                    var said: []const u8 = "";
                    while (try parts.next()) |p| {
                        if (p.file_name) |n| said = req.text($"{said}{n}={try p.save(fs, spool)} ")
                        else said = req.text($"{said}{p.name}:{try p.read_all(req.arena)} ");
                    }
                    return req.respond_text(200, said);
                },
                "/out" => { try req.clear_cookie("who"); return req.respond(204); },
                else => {
                    const f = try req.read_form(struct { note: []const u8, file: Upload }, 1 << 20);
                    return req.respond_text(
                        200, req.text($"{f.note} {f.file.name} {f.file.data.len} {f.file.content_type}")
                    );
                },
            }
        }) catch {}; });
        var arena = mem.Arena.init(a);
        defer arena.deinit();
        const al = arena.allocator();
        const root = fmt.alloc_print(al, $"http://127.0.0.1:{try l.port()}");
        const c = Client{ .io = fs, .a = al };
        const send: Fn([]const u8, []const u8, []const Header) !*Response = |path, body, hs| => c.fetch(
            fmt.alloc_print(al, $"{root}{path}"),
            .{ .method = if (body.len == 0) .get else .post, .body, .headers = hs, .max_redirects = 0 }
        );
        const in = try send("/enter", "name=%E5%B0%8F%E6%BB%A1&age=30&keep=on", &.{});
        defer in.deinit();
        const cookie = in.head.get("set-cookie").!;
        try #expect(in.head.status == 303
            and in.head.get("location").! == "/me?age=30&keep=true"
            and in.head.get("x-site").! == "yes");
        try #expect(cookie == "who=%E5%B0%8F%E6%BB%A1; Path=/; HttpOnly; SameSite=Lax");
        const me = try send("/me?age=30&keep=true", "", &.{.{
            .name = "Cookie",
            .value = "a=1; who=%E5%B0%8F%E6%BB%A1"
        }});
        defer me.deinit();
        try #expect(try me.read_all(al, 100) == "小满 30 true");
        for x in [_][3][]const u8{
            .{ "/enter", "age=3", "'name' is missing\n" },
            .{ "/enter", "name=x&age=old", "'age' can't be read: 'old' (a whole number that fits is wanted)\n" },
            .{ "/me?keep=1", "", "'age' is missing\n" }, .{ "/up", "note=1", "'file' is missing\n" }
        } {
            const bad = try send(x[0], x[1], &.{});
            defer bad.deinit();
            try #expect(bad.head.status == 400 and try bad.read_all(al, 200) == x[2]);
        }
        const out = try send("/out", "", &.{});
        defer out.deinit();
        try #expect(out.head.get("set-cookie").! == "who=; Max-Age=0; Path=/; HttpOnly; SameSite=Lax");
        const parts = "--b\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\nhi\r\n--b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.bin\"\r\nContent-Type: image/png\r\n\r\n\x00\r\n\xff\r\n--b--\r\n";
        const big = mem.alloc(al, u8, 300_000);
        for *x, i in big, [0..) { x.* = if (i % 97 < 4) "\r\n--"[i % 97] else (i % 251) as u8; } // 到处像分界线
        const heavy = [_][]const u8{
            "--line7\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\nhi\r\n--line7\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.bin\"\r\n\r\n",
            big, "\r\n--line7--\r\n"
        }.concat(al);
        const sent = try send("/big", heavy, &.{.{
            .name = "Content-Type",
            .value = "multipart/form-data; boundary=line7"
        }});
        defer sent.deinit();
        try #expect(try sent.read_all(al, 100) == "note:hi a.bin=300000 ");
        try #expect((try io.read_file(fs, al, spool)).eql(big));
        const up = try send("/up", parts, &.{.{ .name = "Content-Type", .value = "multipart/form-data; boundary=b" }});
        defer up.deinit();
        try #expect(try up.read_all(al, 100) == "hi a.bin 4 image/png");
    });
}

test "https：自己的证书开服务，自己的客户端连；拿 http 来连的断开、别的照常。gzip：认的给压了的，不认的给原样，图片不压" {
    const a = testing.allocator();
    const der = #embed_file("../tls/testdata/server_p256.der");
    var b64: [2000]u8 = undefined;
    const pem = fmt.alloc_print(
        a, $"-----BEGIN CERTIFICATE-----\n{base64.encode(&b64, der)}\n-----END CERTIFICATE-----\n"
    );
    defer mem.free(a, pem);
    var id = try tls.Identity.from_pem(a, pem, #embed_file("../tls/testdata/server_p256.key"));
    defer id.deinit();
    try #expect_error(
        error.bad_certificate, tls.Identity.from_pem(a, "nothing", #embed_file("../tls/testdata/server_p256.key"))
    );
    try #expect_error(error.bad_private_key, tls.Identity.from_pem(a, pem, pem));
    var store = tls.RootStore.init(a);
    defer store.deinit();
    try #expect(store.add_pem(pem) == 1);
    try io.run(|fs| => {
        const l = try io.TcpListener.listen(fs, .localhost(0));
        defer l.close(fs);
        var g = io.Group.init(fs, a);
        defer g.deinit();
        try g.spawn(|| => { serve_on(fs, a, l, .{ .tls = &id }, |req| => switch (req.path()) {
            "/long" => req.respond_text(200, #splat([5000]u8, 'x')[0..]),
            "/image" => req.respond(
                200,
                &.{.{ .name = "Content-Type", .value = "image/png" }},
                #splat([5000]u8, 'x')[0..]
            ),
            else => req.respond_text(200, "hi"),
        }) catch {}; });
        const port = try l.port();
        var plain = try io.connect(fs, "localhost", port); // 拿 http 来连
        defer plain.close();
        try plain.write("GET / HTTP/1.1\r\nHost: x\r\n\r\n");
        var arena = mem.Arena.init(a);
        defer arena.deinit();
        const al = arena.allocator();
        const roots = store.roots();
        const c = Client{ .io = fs, .a = al };
        const get: Fn(
            []const u8, bool
        ) !*Response = |path, unpack| => c.fetch(fmt.alloc_print(al, $"https://localhost:{port}{path}"), .{
            .roots = &roots,
            .decompress = unpack,
            .headers = if (unpack) &.{} else &.{.{ .name = "Accept-Encoding", .value = "gzip" }}
        });
        const hi = try get("/", true);
        defer hi.deinit();
        try #expect(try hi.read_all(al, 100) == "hi" and hi.head.get("content-encoding") == null);
        const long = try get("/long", false);
        defer long.deinit();
        try #expect(long.head.get("content-encoding").! == "gzip" and long.head.get("vary").! == "Accept-Encoding");
        try #expect((try long.read_all(al, 9000)).len < 100);
        const same = try get("/long", true);
        defer same.deinit();
        try #expect((try same.read_all(al, 9000)).len == 5000);
        const image = try get("/image", false);
        defer image.deinit();
        try #expect(image.head.get("content-encoding") == null and (try image.read_all(al, 9000)).len == 5000);
    });
}

// 一直往外发，对面不收：到 stall 就断，receive 也跟着回来；发了几条、收的那头怎么结束的写进 how
test fn pouring(req: *Request, how: *List([]const u8)) !void {
    var ws = try req.websocket();
    defer ws.deinit();
    const a = testing.allocator();
    var g = io.Group.init(req.fs, a);
    defer g.deinit();
    const by_hand = req.path() == "/abort";
    try g.spawn(pour, .{ &ws, how });
    if (by_hand) try g.spawn(cut_soon, .{ req.fs, &ws });
    const m = ws.receive() catch {
        how.push("receive came back");
        return g.wait();
    };
    if (m) |x| x.deinit();
    how.push("a message");
}

test fn pour(ws: *WebSocket, how: *List([]const u8)) void {
    const block = #splat([65536]u8, 'x');
    while (true) {
        ws.send_binary(&block) catch |e| {
            how.push(#error_name(e));
            return;
        };
    }
}

test fn cut_soon(fs: io.Io, ws: *WebSocket) void {
    fs.sleep(.from_ms(60)) catch return;
    ws.abort();
}

test "WebSocket：对面一直不收的到时间就断；abort 马上断。正等着的 receive、send 都立刻回来" {
    const a = testing.allocator();
    for path in [_][]const u8{ "/", "/abort" } {
        var how = List([]const u8).init(a);
        defer how.deinit();
        try io.run(|fs| => {
            const l = try io.TcpListener.listen(fs, .localhost(0));
            defer l.close(fs);
            var g = io.Group.init(fs, a);
            defer g.deinit();
            const wait: time.Duration = if (path == "/") .from_ms(80) else .from_secs(600);
            try g.spawn(pouring_server, .{ fs, a, l, wait, &how });
            const url = fmt.alloc_print(a, $"ws://127.0.0.1:{try l.port()}{path}");
            defer mem.free(a, url);
            const c = Client{ .io = fs, .a = a };
            var ws = try c.websocket(url, .{});
            defer ws.deinit();
            const start = time.Instant.now();
            while (how.items.len < 2 and start.elapsed() < .from_secs(5)) try fs.sleep(.from_ms(5)); // 连着，就是不收
        });
        try #expect(how.items.len == 2);
        try #expect(how.items.contains("receive came back"));
    }
}

test fn pouring_server(
    fs: io.Io, a: mem.Allocator, l: io.TcpListener, wait: time.Duration, how: *List([]const u8)
) void {
    serve_on(
        fs,
        a,
        l,
        .{ .limits = .{ .stall = wait }, .on_error = |_, _| => {} },
        |req| => pouring(req, how)
    ) catch {};
}

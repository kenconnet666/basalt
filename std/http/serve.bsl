//*
开一个 HTTP 服务：监听一个地址，一个连接一个协程（事件循环上），每个请求叫一次 handle。

    try http.serve(.{ .port = 8080 }, |req| => switch (req.path()) {
        "/" => req.respond_text(200, "hello"),
        "/items" => req.respond_json(200, items),
        else => req.respond_text(404, "not found"),
    });

自己定的：
- 默认只听本机（127.0.0.1）；给别的机器用写 .host = "0.0.0.0"。
- 都在叫 serve 的这个线程上跑：handle 里等 IO 的用 req.fs（让出给别的连接）；算得久的交给任务池，不然别的连接跟着等。
- handle 返回错误：还没回的回 500，往标准错误记一行（.on_error 换成自己的）；连接断了这种不记。
- 一直跑到出错。要停的自己起事件循环，在一个 Group 里跑 serve_on，取消那个 Group。
要自己管连接的用 Server（server.bsl）。
*//

import std.io;
import std.core.mem;
import .server.{Options, Request, Server};
import .head.{method_name};

pub const ServeOptions = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 8080, // 0 是系统挑一个空着的：on_listen 说是几号
    limits: Options = .{},
    on_listen: ?Fn(u16) void = null,
    on_error: ?Fn(*Request, anyerror) void = null
};

/// 听着，一直跑到出错（地址被占着：error.address_in_use）
pub fn serve(opts: ServeOptions, handle: Fn(*Request) !void) !void {
    const a = mem.c_allocator();
    var ev = try io.Evented.init(a, .{});
    defer ev.deinit();
    return ev.run(listen, .{ ev.io(), a, opts, handle });
}

fn listen(fs: io.Io, a: mem.Allocator, opts: ServeOptions, handle: Fn(*Request) !void) !void {
    var addr = io.Address.parse(opts.host) ?? return error.bad_address;
    addr.port = opts.port;
    const l = try io.TcpListener.listen(fs, addr);
    defer l.close(fs);
    if (opts.on_listen) |f| f(try l.port());
    return serve_on(fs, a, l, opts, handle);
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
    var srv = Server.init(a, conn.reader(), conn.writer(), opts.limits);
    defer srv.deinit();
    while (srv.next() catch null) |req| {
        req.fs = fs;
        handle(req) catch |e| {
            if (e in .{ error.write_failed, error.read_failed, error.canceled, error.connection_reset }) return;
            if (opts.on_error) |f| f(req, e)
            else io.eprintln($"{method_name(req.head.method)} {req.head.target}: error.{e}");
            if (!req.responded) req.respond_text(500, "internal server error\n") catch return;
        };
    }
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.core.fmt;
import .client.{Client};

test const Item = struct { id: u32, name: []const u8 };

test fn echo(req: *Request) !void {
    const a = testing.allocator();
    const x = try req.read_json(Item, a, 1024);
    defer mem.free(a, x.name);
    return req.respond_json(201, x);
}

test fn find(req: *Request) !void {
    const a = testing.allocator();
    const q = try req.query(a, "q") ?? return req.respond_text(200, "none");
    defer mem.free(a, q);
    return req.respond_text(200, q);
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
    try #expect(try get("/find?a=1&q=a%20b%2Bc+d") == "a b+c d" and try get("/find?a=1") == "none");
    try #expect(try get("/bad") == "internal server error\n" and oops == 1);
    const r = try c.fetch(fmt.alloc_print(al, $"{root}/echo"), .{
        .method = .post,
        .body = "{\"id\":7,\"name\":\"x\"}"
    });
    defer r.deinit();
    try #expect(r.head.status == 201 and try r.read_all(al, 100) == "{\"id\":7,\"name\":\"x\"}");
}

test "serve：一个连接一个协程；路径、查询、JSON 进出；处理函数出错回 500、接着服务；取消就停" {
    const a = testing.allocator();
    var ev = try io.Evented.init(a, .{});
    defer ev.deinit();
    try ev.run(exercise, .{ ev.io(), a });
}

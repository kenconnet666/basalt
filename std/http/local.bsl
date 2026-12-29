//*
在自己的测试里开一个服务、当客户端问它（2026-12-29 加的，自己定的；同 Go 的 httptest、Python 的 TestClient）：

    test "加一条、读回来" {
        var app = App.init(testing.allocator());
        defer app.deinit();
        try http.with_server(testing.allocator(), |req| => app.handle(req), |s| => {
            try #expect(try s.get("/notes") == "[]");
            const r = try s.fetch("/notes", .{ .method = .post, .body = "{\"text\":\"hi\"}" });
            defer r.deinit();
            try #expect(r.head.status == 201);
            var ws = try s.websocket("/live");
            defer ws.deinit();
        });
    }

真的监听（127.0.0.1，端口由系统挑）、真的走一遍 HTTP，和线上是同一条路。body 返回就停下、等连接都退出。
*//

import std.core.mem;
import std.core.fmt;
import std.io;
import .client.{Client, FetchOptions, Response};
import .server.{Request};
import .serve.{serve_on};
import .websocket.{WebSocket};

/// 开着的那个服务，和问它的客户端
pub const LocalServer = struct {
    fs: io.Io, // 要等的都用它：s.fs.sleep(…)、另起协程 io.Group.init(s.fs, s.a)
    @arena a: mem.Allocator, // get 给的正文从它分配：body 返回以后一起收
    port: u16,

    /// 连它的客户端（给全地址：s.client().fetch(s.url("/x"), …)）
    pub fn client(self: *const LocalServer) Client {
        return .{ .io = self.fs, .a = self.a };
    }

    pub fn url(self: *const LocalServer, path: []const u8) []const u8 {
        return fmt.alloc_print(self.a, $"http://127.0.0.1:{self.port}{path}");
    }

    /// GET 一个路径，给正文；状态码不看（要看的用 fetch）
    pub fn get(self: *const LocalServer, path: []const u8) ![]const u8 {
        return self.client().get(self.url(path));
    }

    /// 发一个请求，用完 deinit
    @also_called("request", "post", "put", "delete", "patch")
    pub fn fetch(self: *const LocalServer, path: []const u8, opts: FetchOptions = .{}) !*Response {
        return self.client().fetch(self.url(path), opts);
    }

    /// 连上一个 WebSocket，用完 deinit
    @also_called("ws", "connect", "ws_connect")
    pub fn websocket(self: *const LocalServer, path: []const u8, opts: FetchOptions = .{}) !WebSocket {
        return self.client().websocket(fmt.alloc_print(self.a, $"ws://127.0.0.1:{self.port}{path}"), opts);
    }
};

/// 在这台机器上开一个用 handle 处理请求的服务，跑完 body 就停。测自己的服务用
@also_called("test_server", "httptest", "test_client", "TestClient", "TestServer", "NewServer")
pub fn with_server(a: mem.Allocator, handle: Fn(*Request) !void, body: Fn(*const LocalServer) !void) !void {
    var ev = try io.Evented.init(a, .{});
    defer ev.deinit();
    try ev.run(ask, .{ ev.io(), a, handle, body });
}

fn ask(fs: io.Io, a: mem.Allocator, handle: Fn(*Request) !void, body: Fn(*const LocalServer) !void) !void {
    const l = try io.TcpListener.listen(fs, io.Address.parse("127.0.0.1:0").!);
    defer l.close(fs);
    var g = io.Group.init(fs, a);
    defer g.deinit();
    try g.spawn(answer, .{ fs, a, l, handle });
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const s = LocalServer{ .fs, .a = arena.allocator(), .port = try l.port() };
    try body(&s);
}

fn answer(fs: io.Io, a: mem.Allocator, l: io.TcpListener, handle: Fn(*Request) !void) void {
    serve_on(fs, a, l, .{}, handle) catch {}; // 取消了：error.canceled
}

import std.core.testing;

test "with_server：GET、POST、WebSocket 都真的走一遍；body 里的错误交出来；停得下来" {
    const handle: Fn(*Request) !void = |req| => {
        if (req.is_websocket()) {
            var ws = try req.websocket();
            defer ws.deinit();
            try ws.send_text("welcome", true); // 攒着：去收以前替它写出去
            while (try ws.receive()) |m| {
                defer m.deinit();
                try ws.send_text(m.data);
            }
            return;
        }
        if (req.method() == .post) return req.respond_text(201, try req.read_all(req.arena));
        try req.respond_text(200, req.text($"at {req.path()}"));
    };
    try with_server(testing.allocator(), handle, |s| => {
        try #expect(try s.get("/a") == "at /a");
        const r = try s.fetch("/b", .{ .method = .post, .body = "hi" });
        defer r.deinit();
        try #expect(r.head.status == 201 and try r.read_all(s.a, 10) == "hi");
        var ws = try s.websocket("/ws");
        defer ws.deinit();
        for want in [_][]const u8{ "welcome", "echo" } {
            if (want == "echo") try ws.send_text(want);
            const m = (try ws.receive()).!;
            defer m.deinit();
            try #expect(m.data == want);
        }
    });
    try #expect_error(error.nope, with_server(testing.allocator(), handle, |_| => { return error.nope; }));
}

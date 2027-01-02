//*
测试语言服务用的编辑器那一头：不开进程，打开、改、问，走的还是真的消息（分帧、JSON、行列的换算都过一遍）。

    var conf = Conf{};
    var t = lsp.TestClient(Conf).init(testing.allocator(), &conf);
    defer t.deinit();
    const bad = try t.open("a.conf", "port = x\n");                       // 这次发来的诊断
    const at = t.at("a.conf", "port");                                      // 这几个字开头的位置
    const h = try t.ask(lsp.protocol.HoverRequest, .{ .text_document = .{ .uri = "a.conf" }, .position = at });

- 给的是 Handler（自己写 request 的那种）也行。回复、诊断都从 t 自己的 arena 分配，deinit 一起放。
- 服务回了错误的，ask 给 error.request_failed，那句话用 diag.error_said 拿（测试失败时自己会印出来）。
*//

import std.core.collections.{RawList};
import std.core.json;
import std.core.mem;
import std.diag;
import std.io;
import std.jsonrpc;
import std.jsonrpc.framing;
import .documents.{Encoding};
import .protocol;
import .server.{Handler, Server, json_options};
import .service.{Service};

pub const TestClient(T: type) = struct {
    arena: mem.Arena,
    srv: Server,
    service: Service(T),
    sent: RawList(u8) = .{}, // 这一回要给服务的
    got: RawList(u8) = .{},  // 服务这一回发来的
    src: ?io.BytesReader = null, // 服务的两头接在这上面：它一直拿着，要和它活得一样久
    back: ?io.ListWriter = null,
    started: bool = false,
    version: i32 = 0,
    encoding: Encoding = .utf16,
    capabilities: protocol.ServerCapabilities = .{}, // 服务报的能力（头一次打开、问以后才有）

    pub fn init(a: mem.Allocator, app: *T) Self {
        return .{
            .arena = .init(a),
            .srv = .init(io.blocking(), a, io.stdin(), io.stdout()), // 每一回换成内存里的（round）
            .service = .{ .of = app }
        };
    }

    pub fn deinit(self: *Self) void {
        const a = self.srv.ep.a;
        self.srv.deinit();
        self.sent.deinit(a);
        self.got.deinit(a);
        self.arena.deinit();
    }

    /// 打开一个文件；给这次发来的诊断（不查诊断的服务给空的）
    pub fn open(self: *Self, uri: []const u8, text: []const u8) ![]const protocol.Diagnostic {
        self.version += 1;
        return self.tell("textDocument/didOpen", protocol.DidOpenTextDocumentParams{
            .text_document = .{ .uri, .language_id = "", .version = self.version, .text }
        });
    }

    /// 全文换成 text，像用户改完那样
    pub fn change(self: *Self, uri: []const u8, text: []const u8) ![]const protocol.Diagnostic {
        self.version += 1;
        const whole = [_]protocol.TextDocumentContentChangeEvent{
            .{ .text_document_content_change_whole_document = .{ .text } }
        };
        return self.tell("textDocument/didChange", protocol.DidChangeTextDocumentParams{
            .text_document = .{ .uri, .version = self.version }, .content_changes = &whole
        });
    }

    pub fn close(self: *Self, uri: []const u8) ![]const protocol.Diagnostic {
        return self.tell("textDocument/didClose", protocol.DidCloseTextDocumentParams{ .text_document = .{ .uri } });
    }

    /// 开着的 uri 里 what 开头的位置（nth 是第几处，从 0 数）；没有就停下来说
    pub fn at(self: *Self, uri: []const u8, what: []const u8, nth: usize = 0) protocol.Position {
        const doc = self.srv.docs.get(self.arena.allocator(), uri) ?? #panic($"'{uri}' isn't open");
        var from: usize = 0;
        var left = nth;
        while (doc.bytes()[from..].index_of(what)) |i| {
            if (left == 0) return doc.position_of(from + i);
            left -= 1;
            from += i + #max(what.len, 1);
        }
        #panic($"'{what}' isn't in '{uri}'");
    }

    /// 问一句、等答复：ask(protocol.HoverRequest, .{ … })
    pub fn ask(self: *Self, R: type, p: R.Params) !R.Result {
        try self.start();
        const r = try self.round(R.method, p, true);
        if (r.failed) |f| return diag.fail(error.request_failed, $"{R.method}: {f.message}");
        const text = if (r.result) |x| x.text else "null";
        return json.parse(R.Result, self.arena.allocator(), text, json_options);
    }

    fn tell(self: *Self, method: []const u8, p: $P) ![]const protocol.Diagnostic {
        try self.start();
        return (try self.round(method, p, false)).diagnostics;
    }

    fn start(self: *Self) !void {
        if (self.started) return;
        self.started = true;
        const r = try self.round(
            "initialize",
            protocol.InitializeParams{ .process_id = null, .root_uri = null, .capabilities = .{} }, true
        );
        const back = try json.parse(
            protocol.InitializeResult, self.arena.allocator(), (r.result ?? return error.bad_reply).text, json_options
        );
        self.capabilities = back.capabilities;
        _ = try self.round("initialized", protocol.InitializedParams{}, false);
    }

    const Failed = struct { code: i64 = 0, message: []const u8 = "" };
    const Said = struct {
        id: ?i64 = null,
        method: ?[]const u8 = null,
        params: ?json.Raw = null,
        result: ?json.Raw = null,
        error_: ?Failed = null
    };
    const Round = struct {
        result: ?json.Raw = null,
        failed: ?Failed = null,
        diagnostics: []const protocol.Diagnostic = &.{}
    };

    fn put(self: *Self, method: []const u8, p: $P, asks: bool) !void {
        var out = io.ListWriter{ .list = &self.sent, .a = self.srv.ep.a };
        var me = jsonrpc.Endpoint.init(io.blocking(), self.srv.ep.a, io.stdin(), out.writer(), .content_length);
        defer me.deinit();
        me.json = json_options;
        return if (asks) me.call_detached(method, p) else me.notify(method, p);
    }

    // 发一条，让服务跑到没有可读的，收它发来的
    fn round(self: *Self, method: []const u8, p: $P, asks: bool) !Round {
        const a = self.srv.ep.a;
        const al = self.arena.allocator();
        self.sent.clear();
        self.got.clear();
        try self.put(method, p, asks);
        self.src = .init(self.sent.items);
        self.back = .{ .list = &self.got, .a };
        self.srv.ep.reader.deinit(a);
        if (self.src) |*r| self.srv.ep.reader = .{ .r = r.reader() };
        if (self.back) |*w| self.srv.ep.w = w.writer();
        _ = try self.srv.run(&self.service as Handler);
        self.encoding = self.srv.docs.encoding;

        var r = Round{};
        var heard = io.BytesReader.init(self.got.items);
        var frames = framing.Reader{ .r = heard.reader() };
        defer frames.deinit(a);
        while (try frames.next(a, .content_length)) |body| {
            const s = try json.parse(Said, al, body, .{});
            if (s.method) |m| {
                if (m != "textDocument/publishDiagnostics") continue;
                const d = try json.parse(protocol.PublishDiagnosticsParams, al, s.params.!.text, json_options);
                r.diagnostics = d.diagnostics;
            } else {
                r.result = s.result;
                r.failed = s.error_;
            }
        }
        return r;
    }
};

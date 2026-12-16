//*
语言服务器的骨架：生命周期（initialize → initialized → … → shutdown → exit）、能力协商（位置编码、增量同步）、文档表；
别的请求、通知交给用的人的 Handler。

    var srv = lsp.Server.init(fs, a, stdin, stdout);
    // 用完后调用 srv.deinit()，提前返回也要释放。
    srv.info = .{ .name = "mydsl", .version = "0.1" };
    const code = try srv.run(&my as lsp.Handler);    // 跑到 exit；先 shutdown 再 exit 是 0，不然 1（规格这样定）

- initialize：位置编码在客户端列出的里面优先 UTF-8（文档表不用换算），没列就是 UTF-16（规格要求都支持）；文本同步是增量的、要 open / close；
  别的能力照 Handler.capabilities 给的。initialize 以前的请求回 server_not_initialized（-32002）、通知丢掉；shutdown 以后的请求回 invalid_request。
- initialize、shutdown 和 initialize 以前的请求在读的循环里按顺序处理（jsonrpc 的 in_order），别的请求一个一个任务并发跑。
- didOpen / didChange / didClose 先改文档表（srv.docs），再交给 Handler.notification（这时表里已经是新的）。
- trace_to(w)：每个请求、通知往 w 里记一行（从开始算的毫秒、方法、请求的编号、处理用了多久），查客户端发了什么、哪个慢。
*//

import std.io;
import std.core.mem;
import std.core.json;
import std.core.fmt;
import std.core.time;
import std.jsonrpc;
import .protocol;
import .documents.{Documents, Encoding};

// LSP 的 JSON 读写选项：字段 text_document 对键 "textDocument"、整数枚举写成值、null 的可选字段不写
pub const json_options = json.Options{ .case = .camel, .enums = .numbers, .omit_null = true };

// 用的人实现的部分
pub const Handler = interface {
    // initialize 时给出能力（position_encoding、text_document_sync 由 Server 填上）
    fn capabilities(self: *Self, p: *const protocol.InitializeParams) protocol.ServerCapabilities;

    // initialize / shutdown 以外的请求（在自己的任务里）：调 req.reply / req.fail 回复
    fn request(self: *Self, srv: *Server, req: *jsonrpc.Request) void;

    // 通知（在读的循环里，按到的顺序）：initialized、didOpen / didChange / didClose（文档表已经改好）、didSave……；默认不管
    fn notification(self: *Self, srv: *Server, msg: *const jsonrpc.Message) void {
        _ = self;
        _ = srv;
        _ = msg;
    }
};

// 记录里只要 textDocument.uri
const TraceUri = struct { text_document: ?protocol.TextDocumentIdentifier = null };

const starting: u32 = 0;
const running: u32 = 1;
const shut_down: u32 = 2;

pub const Server = struct {
    ep: jsonrpc.Endpoint,
    docs: Documents,
    info: ?protocol.ServerInfo = null, // initialize 的回复里带上
    h: ?Handler = null,
    state: u32 = starting,
    trace: ?io.Writer = null, // 请求、通知的记录（trace_to）
    trace_start: ?time.Instant = null,

    pub fn init(fs: io.Io, a: mem.Allocator, input: io.Reader, output: io.Writer) Server {
        var ep = jsonrpc.Endpoint.init(fs, a, input, output, .content_length);
        ep.json = json_options;
        return .{ .ep, .docs = Documents.init(fs, a) };
    }

    pub fn deinit(self: *Server) void {
        self.docs.deinit();
        self.ep.deinit();
    }

    // 跑到 exit（或者输入完了）；返回进程的退出码
    pub fn run(self: *Server, h: Handler) jsonrpc.Error!u8 {
        self.h = h;
        self.ep.run(self as jsonrpc.Handler) catch |err| return err;
        return if (#atomic_load(&self.state, .acquire) == shut_down) 0 else 1;
    }

    // 每个请求、通知记一行到 w：`毫秒 方法 #编号 用时`；请求在各自的任务里并发跑，一行一次写完（不拆开写）
    pub fn trace_to(self: *Server, w: io.Writer) void {
        self.trace = w;
        self.trace_start = time.Instant.now();
    }

    // msg：带 textDocument.uri 的记上它（编辑器给的原样：盘符的大小写、转义都看得出来）
    fn trace_line(self: *Server, msg: *const jsonrpc.Message, id: []const u8, took: ?time.Duration) void {
        var w = self.trace orelse return;
        var buf: [1024]u8 = undefined;
        const at = self.trace_start.?.elapsed().ms();
        const uri = if (msg.params(TraceUri)) |p| (if (p.text_document) |d| d.uri else "") else |_| "";
        const line = if (took) |d|
            fmt.buf_print(&buf, $"{at:>8} {msg.method} #{id} {d.ns / 1000}us {uri}\n") catch return
        else
            fmt.buf_print(&buf, $"{at:>8} {msg.method} {uri}\n") catch return;
        w.write(line) catch {};
        w.flush() catch {};
    }

    // 往客户端发通知（textDocument/publishDiagnostics、window/logMessage……）
    pub fn notify(self: *Server, method: []const u8, params: $P) jsonrpc.Error!void {
        return self.ep.notify(method, params);
    }

    // 往客户端发请求、等回复（workspace/applyEdit、workspace/configuration……）：只在请求的任务、自己的线程里调，
    // 在 Handler.notification 里调会一直等（回复也要读的循环来读）
    pub fn call(self: *Server, a: mem.Allocator, method: []const u8, params: $P, R: type) jsonrpc.Error!jsonrpc.Reply(R) {
        return self.ep.call(a, method, params, R);
    }

    // 往客户端发请求、不等回复（client/registerCapability 这类不关心结果的）：哪里都能调
    pub fn call_detached(self: *Server, method: []const u8, params: $P) jsonrpc.Error!void {
        return self.ep.call_detached(method, params);
    }

    pub fn publish_diagnostics(self: *Server, p: protocol.PublishDiagnosticsParams) jsonrpc.Error!void {
        return self.ep.notify("textDocument/publishDiagnostics", p);
    }

    pub fn log(self: *Server, kind: protocol.MessageType, message: []const u8) jsonrpc.Error!void {
        return self.ep.notify("window/logMessage", protocol.LogMessageParams{ .type_ = kind, .message });
    }

    // ------------------------------------------------------------ jsonrpc.Handler

    // initialize、shutdown 和 initialize 以前、shutdown 以后到的请求按顺序处理：生命周期的状态和请求、通知的先后对得上
    pub fn in_order(self: *Server, method: []const u8) bool {
        return method == "initialize" or method == "shutdown" or #atomic_load(&self.state, .acquire) != running;
    }

    pub fn request(self: *Server, req: *jsonrpc.Request) void {
        const m = req.method();
        const st = #atomic_load(&self.state, .acquire);
        if (m == "initialize") {
            self.initialize(req, st);
        } else if (st == starting) {
            req.fail(protocol.ErrorCodes.server_not_initialized, "the server isn't initialized yet") catch {};
        } else if (st == shut_down and req.in_order) { // shutdown 以后到的（之前到的、还在跑的照常做完）
            req.fail(jsonrpc.invalid_request, "the server is shutting down") catch {};
        } else if (m == "shutdown") {
            #atomic_store(&self.state, shut_down, .release);
            const none: ?bool = null;
            req.reply(none) catch {};
        } else {
            const t = time.Instant.now();
            self.h.?.request(self, req);
            self.trace_line(&req.msg, req.id.text, t.elapsed());
        }
    }

    pub fn notification(self: *Server, msg: *const jsonrpc.Message) void {
        const m = msg.method;
        self.trace_line(msg, "", null);
        if (m == "exit") {
            self.ep.stop();
            return;
        }
        if (#atomic_load(&self.state, .acquire) != running) return; // initialize 以前、shutdown 以后的通知丢掉（规格）
        if (m == "textDocument/didOpen") {
            if (msg.params(protocol.DidOpenTextDocumentParams)) |p| self.docs.open(p.text_document) catch {} else |_| {}
        } else if (m == "textDocument/didChange") {
            if (msg.params(protocol.DidChangeTextDocumentParams)) |p| self.docs.change(p) catch {} else |_| {}
        } else if (m == "textDocument/didClose") {
            if (msg.params(protocol.DidCloseTextDocumentParams)) |p| self.docs.close(p.text_document.uri) else |_| {}
        }
        self.h.?.notification(self, msg);
    }

    fn initialize(self: *Server, req: *jsonrpc.Request, st: u32) void {
        if (st != starting) {
            req.fail(jsonrpc.invalid_request, "initialize was already called") catch {};
            return;
        }
        const p = req.params_or_fail(protocol.InitializeParams) orelse return;
        var enc = Encoding.utf16;
        if (p.capabilities.general) |g| {
            if (g.position_encodings) |names| {
                for (names) |n| {
                    if (Encoding.from_name(n)) |e| {
                        if (e == .utf8) enc = .utf8;
                    }
                }
            }
        }
        self.docs.encoding = enc;
        var caps = self.h.?.capabilities(&p);
        caps.position_encoding = enc.name();
        caps.text_document_sync = .{ .text_document_sync_options = .{ .open_close = true, .change = .incremental } };
        #atomic_store(&self.state, running, .release);
        req.reply(protocol.InitializeResult{ .capabilities = caps, .server_info = self.info }) catch {};
    }
};

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.core.collections.List;
import std.jsonrpc.framing;

// 测试用的服务器：能悬停；test/text 回文档表里的文字
const Echo = struct {
    notes: u32 = 0,

    pub fn capabilities(self: *Echo, p: *const protocol.InitializeParams) protocol.ServerCapabilities {
        _ = self;
        _ = p;
        return .{ .hover_provider = .{ .boolean = true } };
    }

    pub fn request(self: *Echo, srv: *Server, req: *jsonrpc.Request) void {
        _ = self;
        if (req.method() != "test/text") {
            req.fail(jsonrpc.method_not_found, "no such method") catch {};
            return;
        }
        const p = req.params(protocol.TextDocumentIdentifier) catch return;
        const d = (srv.docs.get(req.arena.allocator(), p.uri) catch return) orelse return;
        req.reply(d.text.bytes) catch {};
    }

    pub fn notification(self: *Echo, srv: *Server, msg: *const jsonrpc.Message) void {
        _ = srv;
        _ = msg;
        self.notes += 1;
    }
};

const ErrorObject = struct {
    code: i64,
    message: []const u8,
};

const Seen = struct {
    id: i64,
    result: ?json.Raw = null,
    error_: ?ErrorObject = null,
};

// 跑一遍：输入是一串消息，给出退出码和按 id 排好的回复
fn session(a: mem.Allocator, msgs: []const []const u8, h: Handler, out: *List(u8)) anyerror!u8 {
    var input: List(u8) = .{};
    var iw = io.ListWriter{ .list = &input, .a };
    for (msgs) |m| (framing.write(iw.writer(), .content_length, m) catch |err| { input.deinit(a); return err; });
    var src = io.BytesReader.init(input.items);
    var ow = io.ListWriter{ .list = out, .a };
    var srv = Server.init(io.blocking(), a, src.reader(), ow.writer());
    const exit_value: anyerror!u8 = srv.run(h);
    srv.deinit();
    input.deinit(a);
    return exit_value;
}

fn replies(al: mem.Allocator, a: mem.Allocator, out: []const u8) anyerror![8]?Seen {
    var got: [8]?Seen = undefined;
    for (&got) |*g| g.* = null;
    var back = io.BytesReader.init(out);
    var r = framing.Reader{ .r = back.reader() };
    const outcome: anyerror![8]?Seen = finish: {
        while (r.next(a, .content_length) catch |err| break :finish err) |body| {
            const s = json.parse(Seen, al, body, .{}) catch |err| break :finish err;
            got[s.id as usize] = s;
        }
        break :finish got;
    };
    r.deinit(a);
    return outcome;
}

test "生命周期：initialize 协商 UTF-8 和增量同步、文档表跟着 didOpen / didChange、shutdown 以后的请求、exit 以后不再读、退出码 0" {
    const a = testing.allocator();
    var out: List(u8) = .{};
    var echo = Echo{};
    const code = session(a, &.{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"processId\":null,\"rootUri\":null,\"capabilities\":{\"general\":{\"positionEncodings\":[\"utf-16\",\"utf-8\"]}}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///a\",\"languageId\":\"x\",\"version\":1,\"text\":\"héllo\\nworld\"}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///a\",\"version\":2},\"contentChanges\":[{\"range\":{\"start\":{\"line\":0,\"character\":1},\"end\":{\"line\":0,\"character\":3}},\"text\":\"e\"}]}}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"test/text\",\"params\":{\"uri\":\"file:///a\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"shutdown\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"test/text\",\"params\":{\"uri\":\"file:///a\"}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"test/text\",\"params\":{\"uri\":\"file:///a\"}}",
    }, &echo as Handler, &out) catch |err| { out.deinit(a); return err; };
    #expect(code == 0) catch |err| { out.deinit(a); return err; };
    #expect(echo.notes == 3) catch |err| { out.deinit(a); return err; }; // initialized、didOpen、didChange

    var arena = mem.Arena.init(a);
    const failed_with: ?anyerror = finish: {
        const al = arena.allocator();
        const got = replies(al, a, out.items) catch |err| break :finish err;
        const init = json.parse(protocol.InitializeResult, al, got[1].?.result.?.text, json_options) catch |err| break :finish err;
        #expect(init.capabilities.position_encoding.? == "utf-8") catch |err| break :finish err;
        #expect(init.capabilities.text_document_sync.?.text_document_sync_options.change.? == .incremental) catch |err| break :finish err;
        #expect(init.capabilities.hover_provider.?.boolean) catch |err| break :finish err;
        #expect((json.parse([]const u8, al, got[2].?.result.?.text, .{}) catch |err| break :finish err) == "hello\nworld") catch |err| break :finish err; // é 是 2 个字节：UTF-8 的列 1～3
        #expect(got[3] != null and got[3].?.error_ == null and got[3].?.result == null) catch |err| break :finish err; // shutdown 回 null
        #expect(got[4].?.error_.?.code == jsonrpc.invalid_request) catch |err| break :finish err;
        #expect(got[5] == null) catch |err| break :finish err; // exit 以后不再读
        break :finish null;
    };
    arena.deinit();
    out.deinit(a);
    if (failed_with) |failure| return failure;
}

test "生命周期：initialize 以前的请求回 server_not_initialized、通知丢掉；没 shutdown 就 exit 是退出码 1" {
    const a = testing.allocator();
    var out: List(u8) = .{};
    var echo = Echo{};
    const code = session(a, &.{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"test/text\",\"params\":{\"uri\":\"file:///a\"}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}",
    }, &echo as Handler, &out) catch |err| { out.deinit(a); return err; };
    #expect(code == 1) catch |err| { out.deinit(a); return err; };
    #expect(echo.notes == 0) catch |err| { out.deinit(a); return err; };
    var arena = mem.Arena.init(a);
    const failed_with: ?anyerror = finish: {
        const got = replies(arena.allocator(), a, out.items) catch |err| break :finish err;
        #expect(got[1].?.error_.?.code == protocol.ErrorCodes.server_not_initialized) catch |err| break :finish err;
        break :finish null;
    };
    arena.deinit();
    out.deinit(a);
    if (failed_with) |failure| return failure;
}

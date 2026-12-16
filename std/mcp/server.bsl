//*
MCP 服务器：工具 / 资源 / 提示的列出和分发，跑在 jsonrpc 上（stdio 是一行一条）。两代协议都认（规格的 dual-era）：
- 2026-07-28 起没有握手：每个请求在 params._meta 里带协议版本（io.modelcontextprotocol/protocolVersion）和客户端的能力；
  认的版本照做，不认的回 -32022 带上认的那几个；server/discover 给出认的版本和能力。
- 2025-11-25、2025-06-18 带 initialize 握手：initialize 回客户端要的版本（认的话；不认就回最新的旧版），之后的请求不用带 _meta。
- 既没握手、请求也没带版本的回 -32602（规格要求）。

    var srv = mcp.Server.init(fs, a, stdin, stdout, .{ .name = "mytool", .version = "0.1" });
    // 用完后调用 srv.deinit()，提前返回也要释放。
    try srv.run(&tools as mcp.Handler);            // 读到输入关掉

- 工具的实参按工具自己的 JSON Schema 的键（原样，不换 camel）：call.args(T)，不对时已经回了工具错误（isError，说是哪个字段，
  模型能自己改；规格 2025-11-25 起这样要求）、给 null；回文字 call.text(…)，工具自己出的错 call.fail(…)；不认识的工具这类协议错误回 -32602。
- 列表不分页（一次给全，规格允许）；资源订阅、列表变了的通知、日志这次不做（自己定的：先满足只读的工具服务器）。
*//

import std.io;
import std.core.mem;
import std.core.json;
import std.core.fmt;
import std.jsonrpc;
import .protocol;

// MCP 的 JSON 读写选项：camelCase 的键（inputSchema、isError……）、null 的可选字段不写
pub const json_options = json.Options{ .case = .camel, .omit_null = true };

// 一次工具调用
pub const Call = struct {
    req: *jsonrpc.Request,
    name: []const u8,
    arguments: ?json.Raw,

    // 实参按 T 读（键照工具的 JSON Schema 原样；没给实参当 {}）；不对时回工具错误（说是哪个字段）、给 null
    pub fn args(self: *Call, T: type) ?T {
        var d = json.Diagnostic{};
        const text = if (self.arguments) |r| r.text else "{}";
        if (json.parse_diag(T, self.arena(), text, .{}, &d)) |v| {
            return v;
        } else |e| {
            const why = fmt.alloc_print(self.arena(), $"invalid arguments for '{self.name}': {#error_name(e)} at {d.path()}") catch "invalid arguments";
            self.fail(why);
            return null;
        }
    }

    // 这次调用的 arena（回复写完一起放）
    pub fn arena(self: *const Call) mem.Allocator {
        return self.req.arena.allocator();
    }

    pub fn reply(self: *Call, r: protocol.CallToolResult) void {
        self.req.reply(r) catch {};
    }

    // 回一段文字
    pub fn text(self: *Call, s: []const u8) void {
        const content = [_]protocol.ContentBlock{.{ .text = .{ .text = s } }};
        self.reply(.{ .content = &content });
    }

    // 工具出错（isError：结果里给模型看，不是协议错误）
    pub fn fail(self: *Call, s: []const u8) void {
        const content = [_]protocol.ContentBlock{.{ .text = .{ .text = s } }};
        self.reply(.{ .content = &content, .is_error = true });
    }
};

// 用的人实现的部分；没有资源、提示的不用写那几个
pub const Handler = interface {
    fn tools(self: *Self) []const protocol.Tool;

    // 调一个工具（名字已经查过在 tools() 里）
    fn call_tool(self: *Self, call: *Call) void;

    fn resources(self: *Self) []const protocol.Resource {
        _ = self;
        return &.{};
    }

    // 读一个资源：req.reply(protocol.ReadResourceResult{ … })；没有回 resource_not_found
    fn read_resource(self: *Self, req: *jsonrpc.Request, uri: []const u8) void {
        _ = self;
        _ = uri;
        req.fail(protocol.resource_not_found, "resource not found") catch {};
    }

    fn prompts(self: *Self) []const protocol.Prompt {
        _ = self;
        return &.{};
    }

    // 取一个提示（名字已经查过在 prompts() 里）：req.reply(protocol.GetPromptResult{ … })
    fn get_prompt(self: *Self, req: *jsonrpc.Request, p: protocol.GetPromptParams) void {
        _ = self;
        _ = p;
        req.fail(jsonrpc.invalid_params, "no such prompt") catch {};
    }
};

const Empty = struct {};

const VersionError = struct {
    supported: []const []const u8,
    requested: []const u8,
};

pub const Server = struct {
    ep: jsonrpc.Endpoint,
    info: protocol.Implementation,
    instructions: ?[]const u8 = null,
    h: ?Handler = null,
    legacy: u32 = 0, // 走过旧版的 initialize：之后的请求不用带 _meta

    pub fn init(fs: io.Io, a: mem.Allocator, input: io.Reader, output: io.Writer, info: protocol.Implementation) Server {
        var ep = jsonrpc.Endpoint.init(fs, a, input, output, .newline);
        ep.json = json_options;
        ep.cancel_method = "notifications/cancelled";
        return .{ .ep, .info };
    }

    pub fn deinit(self: *Server) void {
        self.ep.deinit();
    }

    // 读到输入关掉；返回前等还在跑的请求做完
    pub fn run(self: *Server, h: Handler) jsonrpc.Error!void {
        self.h = h;
        return self.ep.run(self as jsonrpc.Handler);
    }

    // 有什么就报什么能力
    fn capabilities(self: *Server) protocol.ServerCapabilities {
        const h = self.h.?;
        var c = protocol.ServerCapabilities{ .tools = .{ .list_changed = false } };
        if (h.resources().len > 0) c.resources = .{ .subscribe = false, .list_changed = false };
        if (h.prompts().len > 0) c.prompts = .{ .list_changed = false };
        return c;
    }

    // ------------------------------------------------------------ jsonrpc.Handler

    // initialize 按顺序处理：之后到的请求看得到 legacy
    pub fn in_order(self: *Server, method: []const u8) bool {
        _ = self;
        return method == "initialize";
    }

    pub fn notification(self: *Server, msg: *const jsonrpc.Message) void {
        _ = self;
        _ = msg; // notifications/initialized 这类不用管
    }

    pub fn request(self: *Server, req: *jsonrpc.Request) void {
        const m = req.method();
        if (m == "initialize") {
            self.initialize(req);
            return;
        }
        if (m == "server/discover") {
            req.reply(protocol.DiscoverResult{ .supported_versions = &protocol.versions, .capabilities = self.capabilities(), .instructions = self.instructions }) catch {};
            return;
        }
        if (!self.version_ok(req)) return;
        if (m == "ping") {
            req.reply(Empty{}) catch {};
        } else if (m == "tools/list") {
            req.reply(protocol.ListToolsResult{ .tools = self.h.?.tools() }) catch {};
        } else if (m == "tools/call") {
            self.call_tool(req);
        } else if (m == "resources/list") {
            req.reply(protocol.ListResourcesResult{ .resources = self.h.?.resources() }) catch {};
        } else if (m == "resources/read") {
            const p = req.params_or_fail(protocol.ReadResourceParams) orelse return;
            self.h.?.read_resource(req, p.uri);
        } else if (m == "prompts/list") {
            req.reply(protocol.ListPromptsResult{ .prompts = self.h.?.prompts() }) catch {};
        } else if (m == "prompts/get") {
            self.get_prompt(req);
        } else {
            req.fail(jsonrpc.method_not_found, "method not found") catch {};
        }
    }

    fn initialize(self: *Server, req: *jsonrpc.Request) void {
        const p = req.params_or_fail(protocol.InitializeParams) orelse return;
        var version = protocol.versions[1]; // 不认的：回最新的旧版，客户端决定要不要接着用
        for (protocol.versions[1..]) |v| {
            if (v == p.protocol_version) version = v;
        }
        #atomic_store(&self.legacy, 1, .release);
        req.reply(protocol.InitializeResult{ .protocol_version = version, .capabilities = self.capabilities(), .server_info = self.info, .instructions = self.instructions }) catch {};
    }

    // 请求带的协议版本：认的、或者走过 initialize 的给 true；不然回错误给 false
    fn version_ok(self: *Server, req: *jsonrpc.Request) bool {
        const meta = (req.params(protocol.RequestMeta) catch protocol.RequestMeta{})._meta;
        const v = if (meta) |m| m.get(protocol.meta_version) else null;
        if (v) |value| {
            const want = if (value == .string) value.string else "";
            for (protocol.versions) |known| {
                if (known == want) return true;
            }
            req.fail_with(protocol.unsupported_version, "unsupported protocol version", VersionError{ .supported = &protocol.versions, .requested = want }) catch {};
            return false;
        }
        if (#atomic_load(&self.legacy, .acquire) != 0) return true;
        req.fail(jsonrpc.invalid_params, "missing io.modelcontextprotocol/protocolVersion in _meta (or call initialize first)") catch {};
        return false;
    }

    fn call_tool(self: *Server, req: *jsonrpc.Request) void {
        const p = req.params_or_fail(protocol.CallToolParams) orelse return;
        for (self.h.?.tools()) |t| {
            if (t.name == p.name) {
                var call = Call{ .req, .name = p.name, .arguments = p.arguments };
                self.h.?.call_tool(&call);
                return;
            }
        }
        req.fail(jsonrpc.invalid_params, "unknown tool") catch {};
    }

    fn get_prompt(self: *Server, req: *jsonrpc.Request) void {
        const p = req.params_or_fail(protocol.GetPromptParams) orelse return;
        for (self.h.?.prompts()) |pr| {
            if (pr.name == p.name) {
                self.h.?.get_prompt(req, p);
                return;
            }
        }
        req.fail(jsonrpc.invalid_params, "unknown prompt") catch {};
    }
};

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.core.collections.List;
import std.jsonrpc.framing;

const EchoArgs = struct {
    text: []const u8,
};

// 测试用：echo 原样回、boom 回工具错误；一个资源、一个提示
const Tools = struct {
    pub fn tools(self: *Tools) []const protocol.Tool {
        _ = self;
        return &tool_list;
    }

    pub fn call_tool(self: *Tools, call: *Call) void {
        _ = self;
        if (call.name == "boom") {
            call.fail("it broke");
            return;
        }
        const a = call.args(EchoArgs) orelse return;
        call.text(a.text);
    }

    pub fn resources(self: *Tools) []const protocol.Resource {
        _ = self;
        return &resource_list;
    }

    pub fn read_resource(self: *Tools, req: *jsonrpc.Request, uri: []const u8) void {
        _ = self;
        const contents = [_]protocol.ResourceContents{.{ .uri, .mime_type = "text/plain", .text = "hello" }};
        req.reply(protocol.ReadResourceResult{ .contents = &contents }) catch {};
    }

    pub fn prompts(self: *Tools) []const protocol.Prompt {
        _ = self;
        return &prompt_list;
    }

    pub fn get_prompt(self: *Tools, req: *jsonrpc.Request, p: protocol.GetPromptParams) void {
        _ = self;
        _ = p;
        const msgs = [_]protocol.PromptMessage{.{ .role = "user", .content = .{ .text = .{ .text = "review this" } } }};
        req.reply(protocol.GetPromptResult{ .messages = &msgs }) catch {};
    }
};

const tool_list = [_]protocol.Tool{
    .{ .name = "echo", .description = "say it back", .input_schema = .{ .text = "{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}}}" } },
    .{ .name = "boom", .input_schema = .{ .text = "{\"type\":\"object\"}" } },
};
const resource_list = [_]protocol.Resource{.{ .uri = "mem://greeting", .name = "greeting" }};
const prompt_list = [_]protocol.Prompt{.{ .name = "review" }};

const ErrorObject = struct {
    code: i64,
    message: []const u8,
    data: ?json.Value = null,
};

const Seen = struct {
    id: i64,
    result: ?json.Value = null,
    error_: ?ErrorObject = null,
};

// 跑一遍：输入是一行一条的消息，给出按 id 排好的回复
fn session(a: mem.Allocator, al: mem.Allocator, msgs: []const []const u8) anyerror![10]?Seen {
    var input: List(u8) = .{};
    for (msgs) |m| {
        input.append_slice(a, m) catch |err| { input.deinit(a); return err; };
        input.push(a, '\n') catch |err| { input.deinit(a); return err; };
    }
    var src = io.BytesReader.init(input.items);
    var out: List(u8) = .{};
    var ow = io.ListWriter{ .list = &out, .a };
    var tools = Tools{};
    var srv = Server.init(io.blocking(), a, src.reader(), ow.writer(), .{ .name = "t", .version = "1" });
    srv.run(&tools as Handler) catch |err| { srv.deinit(); out.deinit(a); input.deinit(a); return err; };
    var got: [10]?Seen = undefined;
    for (&got) |*g| g.* = null;
    var back = io.BytesReader.init(out.items);
    var r = framing.Reader{ .r = back.reader() };
    const outcome: anyerror![10]?Seen = finish: {
        while (r.next(a, .newline) catch |err| break :finish err) |body| {
            const s = json.parse(Seen, al, body, .{}) catch |err| break :finish err;
            got[s.id as usize] = s;
        }
        break :finish got;
    };
    r.deinit(a);
    srv.deinit();
    out.deinit(a);
    input.deinit(a);
    return outcome;
}

test "旧版：initialize 握手（回客户端要的版本），之后不带 _meta 的请求照做；工具、资源、提示" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    const failed_with: ?anyerror = finish: {
        const got = session(a, arena.allocator(), &.{
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"c\",\"version\":\"1\"}}}",
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{\"text\":\"hi\"}}}",
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"boom\"}}",
            "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"nope\"}}",
            "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"resources/read\",\"params\":{\"uri\":\"mem://greeting\"}}",
            "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"prompts/get\",\"params\":{\"name\":\"review\"}}",
            "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"ping\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{\"text\":3}}}",
        }) catch |err| break :finish err;
        const init = got[1].?.result.?;
        #expect(init.get("protocolVersion").?.string == "2025-06-18") catch |err| break :finish err;
        #expect(init.get("serverInfo").?.get("name").?.string == "t") catch |err| break :finish err;
        #expect(init.get("capabilities").?.get("resources") != null) catch |err| break :finish err;
        const tools = got[2].?.result.?.get("tools").?;
        #expect(tools.array.len == 2 and tools.array[0].get("inputSchema").?.get("type").?.string == "object") catch |err| break :finish err;
        #expect(protocol.result_text(got[3].?.result.?) == "hi") catch |err| break :finish err;
        #expect(got[4].?.result.?.get("isError").?.boolean and protocol.result_text(got[4].?.result.?) == "it broke") catch |err| break :finish err;
        #expect(got[5].?.error_.?.code == jsonrpc.invalid_params) catch |err| break :finish err;
        #expect(got[6].?.result.?.get("contents").?.array[0].get("text").?.string == "hello") catch |err| break :finish err;
        #expect(got[7].?.result.?.get("messages").?.array[0].get("role").?.string == "user") catch |err| break :finish err;
        #expect(got[8].?.result.? == .object) catch |err| break :finish err;
        #expect(got[9].?.result.?.get("isError").?.boolean and protocol.result_text(got[9].?.result.?) == "invalid arguments for 'echo': wrong_type at $.text") catch |err| break :finish err;
        break :finish null;
    };
    arena.deinit();
    if (failed_with) |failure| return failure;
}

test "新版：server/discover；请求在 _meta 里带版本，不认的回 -32022 带上认的；没握手也没带版本的回 -32602" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    const failed_with: ?anyerror = finish: {
        const got = session(a, arena.allocator(), &.{
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"server/discover\",\"params\":{}}",
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{\"text\":\"yo\"},\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}",
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/list\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"1900-01-01\"}}}",
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/list\"}",
        }) catch |err| break :finish err;
        const d = got[1].?.result.?;
        #expect(d.get("supportedVersions").?.array[0].string == protocol.latest) catch |err| break :finish err;
        #expect(d.get("capabilities").?.get("tools") != null) catch |err| break :finish err;
        #expect(protocol.result_text(got[2].?.result.?) == "yo") catch |err| break :finish err;
        const e = got[3].?.error_.?;
        #expect(e.code == protocol.unsupported_version) catch |err| break :finish err;
        #expect(e.data.?.get("requested").?.string == "1900-01-01") catch |err| break :finish err;
        #expect(e.data.?.get("supported").?.array.len == protocol.versions.len) catch |err| break :finish err;
        #expect(got[4].?.error_.?.code == jsonrpc.invalid_params) catch |err| break :finish err;
        break :finish null;
    };
    arena.deinit();
    if (failed_with) |failure| return failure;
}

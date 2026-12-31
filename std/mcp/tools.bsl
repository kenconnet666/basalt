//*
结构体的方法直接当工具：标上 @mcp.Tool 的方法就是，方法名是工具名、文档注释是给模型看的说明，参数的 JSON Schema 由类型生成
（json.schema：字段的文档注释是各个参数的说明，有默认值的能不写），实参读好、查好了再调。

    const Notes = struct {
        list: RawList([]const u8) = .{},

        /// Search the notes; returns the ones that contain the text
        @mcp.Tool(.{ .read_only = true })
        pub fn find(self: *Notes, @arena a: mem.Allocator, q: struct {
            /// text to look for
            text: []const u8,
            limit: u32 = 20
        }) ![]const []const u8 { … }
    };

    pub fn main() !void {
        var notes = Notes{};
        try mcp.serve_stdio(&notes, .{ .name = "notes", .version = "0.1" });   // 读到标准输入关掉
    }

- 参数（self 以后，先后随便）：一个结构体是工具的参数；mem.Allocator 是这次调用的 arena（回复写完一起放）；io.Io 是服务器跑在上面的那个
  （读文件、上网、睡都经它）；*mcp.Call 自己管回复（图片、几段内容）。
- 返回：文字就是回复；结构体、数组这些写成 JSON（结构体另外放进 structuredContent）；void 回 "ok"（自己用 Call 回过的不算）；
  返回的错误是工具错误（isError，模型看得到名字，能自己改了再试）；要说清楚的自己 call.fail("…")。
- 参数多写了不认识的键是错（schema 里也写着 additionalProperties: false）：拼错的可选参数悄悄不管的话，模型不知道自己写错了。
- 一次只跑一个工具（客户端会几个一起发，结构体里的东西不用自己加锁）；慢的、自己管得好并发的标 .parallel = true。
- 结构体还可以照 Handler 写 resources / read_resource、prompts / get_prompt。
*//

import std.core.fmt;
import std.core.json;
import std.core.mem;
import std.core.types;
import std.io;
import std.jsonrpc;
import .protocol;
import .server.{Call, Handler, Server};

/// 标在方法上：这个方法是一个工具。不写的都照方法来；几个提示是给客户端看的（只读的不用每次问人）
pub const Tool = struct {
    name: []const u8 = "", // 不写是方法名
    title: ?[]const u8 = null,
    read_only: ?bool = null, // 不改任何东西
    destructive: ?bool = null, // 会删、会盖掉
    idempotent: ?bool = null, // 同样的参数再调一次没有别的效果
    open_world: ?bool = null, // 碰得到外面的世界（网络）
    parallel: bool = false // 能和别的工具同时跑
};

/// 标准输入输出上的 MCP 服务器：app 里标了 @mcp.Tool 的方法是工具。读到输入关掉
pub fn serve_stdio(app: *$S, info: protocol.Implementation, instructions: ?[]const u8 = null) !void {
    const fs = io.blocking();
    const a = mem.c_allocator();
    var srv = Server.init(fs, a, io.stdin(), io.stdout(), info);
    defer srv.deinit();
    srv.instructions = instructions;
    var box = try Toolbox(S).init(fs, a, app);
    defer box.deinit();
    return srv.run(&box as Handler);
}

/// 把 S 里标了 @mcp.Tool 的方法接成 Handler：自己管传输时用（srv.run(&box as mcp.Handler)）
pub fn Toolbox(S: type) type {
    return struct {
        of: *S,
        fs: io.Io,
        list: []protocol.Tool,
        arena: *mem.Arena,
        a: mem.Allocator,
        turn: io.Mutex = .{},

        pub fn init(fs: io.Io, a: mem.Allocator, of: *S) !Self {
            const arena = mem.create(a, mem.Arena);
            arena.* = mem.Arena.init(a);
            errdefer { arena.deinit(); mem.destroy(a, arena); }
            const al = arena.allocator();
            comptime var n: usize = 0;
            for d in #decls(S) { if (comptime tool_of(S, d.name) != null) n += 1; }
            if (comptime n == 0)
                #compile_error($"mcp: {#type_name(S)} has no tools: put @mcp.Tool on the methods a client may call");
            const list = mem.alloc(al, protocol.Tool, n);
            var i: usize = 0;
            for d in #decls(S) {
                const t = comptime tool_of(S, d.name) ?? continue;
                const F = #TypeOf(#field(S, d.name));
                const Shape = comptime ParamsOf(S, F);
                list[i] = .{
                    .name = if (t.name.len != 0) t.name else d.name, .title = t.title,
                    .description = if (d.doc.len != 0) d.doc.trim() else null,
                    .input_schema = .{ .text = try json.schema(Shape, al, strict) },
                    .annotations = .{
                        .read_only_hint = t.read_only, .destructive_hint = t.destructive,
                        .idempotent_hint = t.idempotent, .open_world_hint = t.open_world
                    }
                };
                i += 1;
            }
            return .{ .of, .fs, .list, .arena, .a };
        }

        @arena // 只放内存
        pub fn deinit(self: *Self) void {
            self.arena.deinit();
            mem.destroy(self.a, self.arena);
        }

        pub fn tools(self: *Self) []const protocol.Tool {
            return self.list;
        }

        pub fn call_tool(self: *Self, call: *Call) void {
            for d in #decls(S) {
                const t = comptime tool_of(S, d.name) ?? continue;
                if (call.name == (if (t.name.len != 0) t.name else d.name))
                    return self.invoke(#field(S, d.name), t.parallel, call);
            }
        }

        fn invoke(self: *Self, f: $F, parallel: bool, call: *Call) void {
            var args: types.ArgsOf(F) = undefined;
            for p, i in #params(F), #fields(#TypeOf(args)) {
                #field(args, i.name) = if (comptime p.type == *S or p.type == *const S) self.of
                    else if (comptime p.type == *Call) call
                    else if (comptime p.type == mem.Allocator) call.arena()
                    else if (comptime p.type == io.Io) self.fs
                    else call.args(p.type, strict) ?? return;
            }
            var turn: ?io.Mutex.Guard = if (parallel) null else self.turn.lock(self.fs);
            defer { if (turn) |*g| g.deinit(); }
            const R = #return_type(F);
            if (comptime #type_kind(R) == .error_union) {
                answer(call, #call(f, args) catch |e| return call.fail(#error_name(e)));
            } else answer(call, #call(f, args));
        }

        pub fn resources(self: *Self) []const protocol.Resource {
            return if (comptime #has_method(S, "resources")) self.of.resources() else &.{};
        }

        pub fn read_resource(self: *Self, req: *jsonrpc.Request, uri: []const u8) void {
            if (comptime #has_method(S, "read_resource")) return self.of.read_resource(req, uri);
            req.fail(protocol.resource_not_found, "resource not found") catch {};
        }

        pub fn prompts(self: *Self) []const protocol.Prompt {
            return if (comptime #has_method(S, "prompts")) self.of.prompts() else &.{};
        }

        pub fn get_prompt(self: *Self, req: *jsonrpc.Request, p: protocol.GetPromptParams) void {
            if (comptime #has_method(S, "get_prompt")) return self.of.get_prompt(req, p);
            req.fail(jsonrpc.invalid_params, "no such prompt") catch {};
        }
    };
}

const strict = json.Options{ .ignore_unknown = false };

fn tool_of(S: type, comptime name: []const u8) ?Tool {
    if (!#has_method(S, name)) return null;
    return #attr(#field(S, name), Tool);
}

// 工具的参数：方法里那个结构体；没有的是空的
fn ParamsOf(S: type, F: type) type {
    comptime var Out: type = struct {};
    comptime var n: usize = 0;
    for p in #params(F) {
        if (p.type == *S or p.type == *const S or p.type == *Call or p.type == mem.Allocator or p.type == io.Io)
            continue;
        if (#type_kind(p.type) != .struct_)
            #compile_error($"mcp: a tool takes its arguments as one struct (each field is an argument, its doc comment the description), found {#type_name(p.type)}");
        n += 1;
        Out = p.type;
    }
    if (n > 1) #compile_error("mcp: a tool takes one struct of arguments, this one has two");
    return Out;
}

fn answer(call: *Call, v: $T) void {
    if (comptime T == void) {
        if (!call.answered) call.text("ok");
    } else if (comptime T == protocol.CallToolResult) {
        call.reply(v);
    } else if (comptime #type_kind(T) == .slice and #elem(T) == u8) {
        call.text(v);
    } else {
        const text = json.to_text(call.arena(), v) catch |e| return call.fail(#error_name(e));
        const content = [_]protocol.ContentBlock{.{ .text = .{ .text } }};
        call.reply(.{
            .content = &content, .structured_content = if (comptime #type_kind(T) == .struct_) .{ .text } else null
        });
    }
}

// ---------------------------------------------------------------- 测试

import std.core.collections.{List};
import std.core.testing;
import .protocol.{result_is_error, result_text};

const Sum = struct {
    /// the first one
    a: i64,
    b: i64 = 1
};

const Desk = struct {
    calls: u32 = 0,

    /// Add two numbers
    @Tool(.{ .read_only = true })
    pub fn add(self: *Desk, q: Sum) i64 {
        self.calls += 1;
        return q.a + q.b;
    }

    @Tool(.{ .name = "greet" })
    pub fn hello(_: *Desk, a: mem.Allocator, _: io.Io, q: struct {
        /// who to greet
        name: []const u8
    }) ![]const u8 {
        if (q.name.len == 0) return error.empty_name;
        return fmt.alloc_print(a, $"hello, {q.name}");
    }

    @Tool
    pub fn stats(self: *const Desk) struct { calls: u32 } { return .{ .calls = self.calls }; }

    @Tool
    pub fn clear(self: *Desk) void { self.calls = 0; }

    pub fn not_a_tool(_: *Desk) void {}
};

const Reply = struct { id: i64 = 0, result: ?json.Value = null };

test "标了 @mcp.Tool 的方法是工具：说明、参数的 schema 从类型来；多写的键、类型不对、返回的错误都是工具错误" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var input = List(u8).init(al);
    input.append_slice("{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"c\",\"version\":\"1\"}}}\n");
    input.append_slice("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}\n");
    for x, i in [_][]const u8{
        "\"add\",\"arguments\":{\"a\":2}", "\"add\",\"arguments\":{\"a\":2,\"c\":4}",
        "\"greet\",\"arguments\":{\"name\":\"\"}",
        "\"greet\",\"arguments\":{\"name\":\"沈川\"}", "\"stats\"", "\"clear\""
    }, [2..) {
        const line = fmt.alloc_print(
            al, $"{{\"jsonrpc\":\"2.0\",\"id\":{i},\"method\":\"tools/call\",\"params\":{{\"name\":{x}}}}}\n"
        );
        input.append_slice(line);
    }
    var src = io.BytesReader.init(input.items);
    var out = List(u8).init(al);
    var srv = Server.init(io.blocking(), a, src.reader(), out.writer(), .{ .name = "desk", .version = "1" });
    defer srv.deinit();
    var desk = Desk{};
    var box = try Toolbox(Desk).init(io.blocking(), a, &desk);
    defer box.deinit();
    try srv.run(&box as Handler);
    var got: [8]json.Value = undefined; // 几个请求同时跑：按编号收
    for line in out.items.lines() {
        const r = try json.parse(Reply, al, line);
        got[r.id as usize] = r.result ?? .nil;
    }
    const tools = got[1].get("tools").!.array;
    try #expect(tools.len == 4 and tools[0].get("description").!.string == "Add two numbers");
    const first = tools[0].get("inputSchema").!.get("properties").!.get("a").!;
    try #expect(first.get("description").!.string == "the first one" and tools[1].get("name").!.string == "greet");
    const who = tools[1].get("inputSchema").!.get("properties").!.get("name").!; // 就地写的参数，注释也是说明
    try #expect(who.get("description").!.string == "who to greet");
    try #expect(result_text(got[2]) == "3");
    try #expect(result_is_error(got[3]) and result_text(got[3]).contains("unknown_field at $.c"));
    try #expect(result_is_error(got[4]) and result_text(got[4]) == "empty_name");
    try #expect(result_text(got[5]) == "hello, 沈川");
    try #expect(got[6].get("structuredContent").!.get("calls") != null and result_text(got[7]) == "ok");
}

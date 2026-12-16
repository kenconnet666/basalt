//*
一端：读消息、分发、回复，也往对面发请求和通知（JSON-RPC 2.0 是对称的：客户端、服务器都是它）。

    var ep = jsonrpc.Endpoint.init(fs, a, input, output, .content_length);
    // 用完后调用 ep.deinit()，提前返回也要释放。
    try ep.run(&server as jsonrpc.Handler);            // 读到流完了为止，返回前等所有请求做完

- 通知按到的顺序在读的循环里处理（LSP 的 didChange 要按顺序）；请求一个一个任务并发跑（io.Group），处理函数调 req.reply / req.fail 回复，
  没回复的补一个 internal_error，对面发取消的通知（ep.cancel_method：LSP 的 $/cancelRequest {id}，MCP 的 notifications/cancelled {requestId}）
  取消了的补 request_cancelled（-32800）；取消只停这一个请求的任务（事件版；阻塞版的线程打不断，只记下 canceled）
- ep.call(a, "方法", 参数, R) 往对面发请求、等回复，给出 .ok（结果按 R 解析）或 .err（对面的错误码和说明）；ep.notify 发通知
- 每条消息一个 arena：解析出来的方法名、参数都在里面，请求做完一起放
- 坏的 JSON 回 parse_error、形状不对回 invalid_request（id 是 null）；批量（数组）的消息不支持（LSP、MCP 都不用），当 invalid_request
- ep.json：参数、结果、通知按它读写（LSP 是 .{ .case = .camel, .enums = .numbers, .omit_null = true }：字段 text_document 对键 "textDocument"）
- Handler.in_order 说是 true 的请求在读的循环里按到的顺序处理、不起任务（LSP 的 initialize / shutdown：生命周期的状态要和前后的通知排好先后），不能取消
- ep.stop()：处理完这一条就不再读（LSP 的 exit），run 照样等还在跑的请求做完
*//

import std.io;
import std.core.mem;
import std.core.fmt;
import std.core.json;
import std.core.collections.{List, HashMap};
import .framing;

// 标准的错误码（JSON-RPC 2.0；request_cancelled 是 LSP 加的）
pub const parse_error: i64 = -32700;
pub const invalid_request: i64 = -32600;
pub const method_not_found: i64 = -32601;
pub const invalid_params: i64 = -32602;
pub const internal_error: i64 = -32603;
pub const request_cancelled: i64 = -32800;

pub const Error = error{ read_failed, bad_header, too_big, end_of_stream, write_failed, out_of_memory, system_resources, bad_result };

// 处理收到的消息
pub const Handler = interface {
    // 一个请求（在自己的任务里）：处理完调 req.reply(结果) 或 req.fail(码, 说明)
    fn request(self: *Self, req: *Request) void;
    // 一个通知（在读的循环里，按到的顺序）
    fn notification(self: *Self, msg: *const Message) void;

    // 这个请求要不要在读的循环里按顺序处理（不起任务）；默认都起任务
    fn in_order(self: *Self, method: []const u8) bool {
        _ = self;
        _ = method;
        return false;
    }
};

// 收到的一条：方法和参数（参数按要的类型解析，从这条消息的 arena 分配）
pub const Message = struct {
    method: []const u8,
    params_raw: ?json.Raw,
    a: mem.Allocator,
    opts: json.Options = .{},

    pub fn params(self: *const Message, T: type) json.Error!T {
        const text = if (self.params_raw) |p| p.text else "null";
        return json.parse(T, self.a, text, self.opts);
    }
};

pub const Request = struct {
    msg: Message,
    id: json.Raw,
    ep: *Endpoint,
    arena: *mem.Arena,
    ticket: ?usize = null,
    replied: bool = false,
    canceled: bool = false, // 对面发了 $/cancelRequest
    in_order: bool = false, // 在读的循环里按顺序处理的（Handler.in_order 说要的；没起任务，不能取消）

    pub fn method(self: *const Request) []const u8 {
        return self.msg.method;
    }

    pub fn params(self: *const Request, T: type) json.Error!T {
        return self.msg.params(T);
    }

    // 读参数；不对时回 invalid_params（说出错的地方：wrong_type at $.position.line）、给 null
    pub fn params_or_fail(self: *Request, T: type) ?T {
        var d = json.Diagnostic{};
        const text = if (self.msg.params_raw) |p| p.text else "null";
        if (json.parse_diag(T, self.msg.a, text, self.msg.opts, &d)) |v| {
            return v;
        } else |e| {
            const why = fmt.alloc_print(self.msg.a, $"invalid params: {#error_name(e)} at {d.path()}") catch "invalid params";
            self.fail(invalid_params, why) catch {};
            return null;
        }
    }

    // 回结果（json.write 写得出的任何值）
    pub fn reply(self: *Request, result: $T) Error!void {
        self.replied = true;
        var body: List(u8) = .{};
        var w = io.ListWriter{ .list = &body, .a = self.ep.a };
        write_reply(w.writer(), self.id, result, self.ep.json) catch { body.deinit(self.ep.a); return error.out_of_memory; };
        const exit_value: Error!void = self.ep.send(body.items);
        body.deinit(self.ep.a);
        return exit_value;
    }

    // 回错误
    pub fn fail(self: *Request, code: i64, message: []const u8) Error!void {
        self.replied = true;
        return self.ep.send_error(self.id, code, message);
    }

    // 回错误，带 data（json.write 写得出的任何值，按 ep.json 写）
    pub fn fail_with(self: *Request, code: i64, message: []const u8, data: $D) Error!void {
        self.replied = true;
        var body: List(u8) = .{};
        var w = io.ListWriter{ .list = &body, .a = self.ep.a };
        write_error_data(w.writer(), self.id, code, message, data, self.ep.json) catch { body.deinit(self.ep.a); return error.out_of_memory; };
        const exit_value: Error!void = self.ep.send(body.items);
        body.deinit(self.ep.a);
        return exit_value;
    }
};

// 对面回的错误
pub const RemoteError = struct {
    code: i64,
    message: []const u8,
};

// call 的回复：结果或者对面的错误
pub const Reply(R: type) = union(enum) {
    ok: R,
    err: RemoteError,
};

const ErrorObject = struct {
    code: i64,
    message: []const u8,
};

// 读进来的一条消息的样子（请求、通知、回复都按它读，看哪些字段在）
const Envelope = struct {
    id: ?json.Raw = null,
    method: ?[]const u8 = null,
    params: ?json.Raw = null,
    result: ?json.Raw = null,
    error_: ?ErrorObject = null,
};

// 等对面回复的
const Waiter = struct {
    done: io.Event = .{},
    result: []u8 = &.{},
    code: ?i64 = null,
    message: []u8 = &.{},
};

pub const Endpoint = struct {
    fs: io.Io,
    a: mem.Allocator,
    reader: framing.Reader,
    w: io.Writer,
    kind: framing.Framing,
    group: io.Group,
    write_lock: io.Mutex = .{},
    state_lock: io.Mutex = .{}, // running、pending
    running: HashMap([]const u8, *Request) = .{}, // 还在跑的请求：id 的文字 → 请求
    pending: HashMap(i64, *Waiter) = .{},         // 发出去还没回的请求
    next_id: i64 = 1,
    stopping: u32 = 0,        // stop() 设上：读的循环处理完这一条就停
    cancel_method: []const u8 = "$/cancelRequest", // 对面取消请求的通知（MCP 是 notifications/cancelled）
    json: json.Options = .{}, // 参数、结果、通知按它读写

    pub fn init(fs: io.Io, a: mem.Allocator, input: io.Reader, output: io.Writer, kind: framing.Framing) Endpoint {
        return .{ .fs, .a, .reader = .{ .r = input }, .w = output, .kind, .group = io.Group.init(fs, a) };
    }

    pub fn deinit(self: *Endpoint) void {
        self.reader.deinit(self.a);
        self.running.deinit(self.a);
        self.pending.deinit(self.a);
    }

    // 读到流完了、或者 stop() 为止；返回前等所有请求做完
    pub fn run(self: *Endpoint, h: Handler) Error!void {
        const failed_with: ?Error = finish: {
            while (#atomic_load(&self.stopping, .acquire) == 0) {
                const body = (self.reader.next(self.a, self.kind) catch |cause| break :finish cause) orelse break;
                self.dispatch(h, body) catch |cause| break :finish cause;
            }
            break :finish null;
        };
        self.group.wait();
        if (failed_with) |failure| return failure;
    }

    // 不再读（在处理函数里调：处理完这一条就停）
    pub fn stop(self: *Endpoint) void {
        #atomic_store(&self.stopping, 1, .release);
    }

    // 发通知
    pub fn notify(self: *Endpoint, method: []const u8, params: $P) Error!void {
        var body: List(u8) = .{};
        var w = io.ListWriter{ .list = &body, .a = self.a };
        write_call(w.writer(), null, method, params, self.json) catch { body.deinit(self.a); return error.out_of_memory; };
        const exit_value: Error!void = self.send(body.items);
        body.deinit(self.a);
        return exit_value;
    }

    // 发请求、等回复：结果按 R 解析，从 a 分配
    pub fn call(self: *Endpoint, a: mem.Allocator, method: []const u8, params: $P, R: type) Error!Reply(R) {
        var wt = Waiter{};
        const id = #atomic_rmw(&self.next_id, .add, 1, .acq_rel);
        {
            var g = self.state_lock.lock(self.fs);
            self.pending.put(self.a, id, &wt) catch { g.deinit(); return error.out_of_memory; };
            g.deinit();
        }
        var body: List(u8) = .{};
        var w = io.ListWriter{ .list = &body, .a = self.a };
        write_call(w.writer(), id, method, params, self.json) catch { body.deinit(self.a); return error.out_of_memory; };
        self.send(body.items) catch |cause| { body.deinit(self.a); return cause; };
        wt.done.wait(self.fs);
        const outcome: Error!Reply(R) = finish: {
            if (wt.code) |code| {
                const msg = mem.dupe(a, u8, wt.message) catch break :finish error.out_of_memory;
                break :finish .{ .err = .{ .code, .message = msg } };
            }
            const value = json.parse(R, a, wt.result, self.json) catch break :finish error.bad_result;
            break :finish .{ .ok = value };
        };
        mem.free(self.a, wt.message);
        mem.free(self.a, wt.result);
        body.deinit(self.a);
        return outcome;
    }

    // 发请求、不等回复（回复到了丢掉）：通知在读的循环里处理，在那里调 call 等不到回复（回复也要这个循环来读），
    // 不关心结果的请求（LSP 的 client/registerCapability 这类）用这个
    pub fn call_detached(self: *Endpoint, method: []const u8, params: $P) Error!void {
        const id = #atomic_rmw(&self.next_id, .add, 1, .acq_rel);
        var body: List(u8) = .{};
        var w = io.ListWriter{ .list = &body, .a = self.a };
        write_call(w.writer(), id, method, params, self.json) catch { body.deinit(self.a); return error.out_of_memory; };
        const exit_value: Error!void = self.send(body.items);
        body.deinit(self.a);
        return exit_value;
    }

    // 一条消息：请求交给任务，通知就地处理，回复配上等它的 call
    fn dispatch(self: *Endpoint, h: Handler, body: []const u8) Error!void {
        const arena = mem.create(self.a, mem.Arena) catch return error.out_of_memory;
        arena.* = mem.Arena.init(self.a);
        var handed = false; // 交给请求的任务了：任务做完再放

        const al = arena.allocator();
        var env: Envelope = undefined;
        if (json.parse(Envelope, al, body, .{})) |v| {
            env = v;
        } else |e| {
            const shape = e == error.wrong_type or e == error.missing_field;
            const exit_value: Error!void = self.send_error(.{ .text = "null" }, if (shape) invalid_request else parse_error, if (shape) "invalid request" else "parse error");
            if (!handed) {
                arena.deinit();
                mem.destroy(self.a, arena);
            }
            return exit_value;
        }
        if (env.method) |method| {
            const msg = Message{ .method, .params_raw = env.params, .a = al, .opts = self.json };
            if (env.id) |id| {
                const req = mem.create(self.a, Request) catch { if (!handed) {
                    arena.deinit();
                    mem.destroy(self.a, arena);
                } return error.out_of_memory; };
                req.* = .{ .msg, .id, .ep = self, .arena };
                if (h.in_order(method)) { // 就地按顺序处理（serve 放掉这条消息的东西）
                    req.in_order = true;
                    handed = true;
                    serve(self, h, req);
                    if (!handed) {
                        arena.deinit();
                        mem.destroy(self.a, arena);
                    }
                    return;
                }
                // 拿着 state_lock 起任务、记票：阻塞版的线程马上就跑，它做完以前要先拿这把锁（forget），req 不会在记票之前被放掉
                var g = self.state_lock.lock(self.fs);
                self.running.put(self.a, id.text, req) catch {
                    mem.destroy(self.a, req);
                    g.deinit();
                    if (!handed) {
                        arena.deinit();
                        mem.destroy(self.a, arena);
                    }
                    return error.out_of_memory;
                };
                if (self.group.spawn_unit(serve, .{ self, h, req })) |t| {
                    req.ticket = t;
                    handed = true;
                } else |e| {
                    _ = self.running.remove(id.text);
                    mem.destroy(self.a, req);
                    const exit_value: Error!void = if (e == error.out_of_memory) error.out_of_memory else error.system_resources;
                    g.deinit();
                    if (!handed) {
                        arena.deinit();
                        mem.destroy(self.a, arena);
                    }
                    return exit_value;
                }
                g.deinit();
                if (!handed) {
                    arena.deinit();
                    mem.destroy(self.a, arena);
                }
                return;
            }
            if (method == self.cancel_method) { const exit_value: Error!void = self.cancel_from(&msg); if (!handed) {
                arena.deinit();
                mem.destroy(self.a, arena);
            } return exit_value; };
            h.notification(&msg);
            if (!handed) {
                arena.deinit();
                mem.destroy(self.a, arena);
            }
            return;
        }
        const id = env.id orelse { if (!handed) {
            arena.deinit();
            mem.destroy(self.a, arena);
        } return; }; // 没有 id 也没有方法：不认识的，不回
        const n = fmt.parse_int(i64, id.text, 10) catch { if (!handed) {
            arena.deinit();
            mem.destroy(self.a, arena);
        } return; }; // 不是我们发的 id
        var waiter: ?*Waiter = null;
        {
            var g = self.state_lock.lock(self.fs);
            waiter = self.pending.remove(n);
            g.deinit();
        }
        const wt = waiter orelse { if (!handed) {
            arena.deinit();
            mem.destroy(self.a, arena);
        } return; };
        if (env.error_) |eo| {
            wt.code = eo.code;
            wt.message = mem.dupe(self.a, u8, eo.message) catch &.{};
        } else {
            const text = if (env.result) |r| r.text else "null";
            wt.result = mem.dupe(self.a, u8, text) catch &.{};
        }
        wt.done.set(self.fs);
        if (!handed) {
            arena.deinit();
            mem.destroy(self.a, arena);
        }
    }

    // 对面取消一个还在跑的请求：标上 canceled，事件版再停它的任务
    fn cancel_from(self: *Endpoint, msg: *const Message) Error!void {
        const p = msg.params(CancelParams) catch return;
        const target = p.id orelse p.request_id orelse return;
        var g = self.state_lock.lock(self.fs);
        const req = self.running.get(target.text) orelse { g.deinit(); return; };
        req.canceled = true;
        if (req.ticket) |t| self.group.cancel_unit(t);
        g.deinit();
    }

    fn forget(self: *Endpoint, req: *Request) void {
        var g = self.state_lock.lock(self.fs);
        _ = self.running.remove(req.id.text);
        g.deinit();
    }

    // 发一条（几个任务同时回的时候排队写）
    fn send(self: *Endpoint, body: []const u8) Error!void {
        var g = self.write_lock.lock(self.fs);
        framing.write(self.w, self.kind, body) catch { g.deinit(); return error.write_failed; };
        g.deinit();
    }

    fn send_error(self: *Endpoint, id: json.Raw, code: i64, message: []const u8) Error!void {
        var body: List(u8) = .{};
        var w = io.ListWriter{ .list = &body, .a = self.a };
        write_error(w.writer(), id, code, message) catch { body.deinit(self.a); return error.out_of_memory; };
        const exit_value: Error!void = self.send(body.items);
        body.deinit(self.a);
        return exit_value;
    }
};

// 取消的参数：LSP 是 {id}，MCP 是 {requestId}（camel 时对 request_id）
const CancelParams = struct {
    id: ?json.Raw = null,
    request_id: ?json.Raw = null,
};

// 请求的任务：处理、补上没回的回复、放掉这条消息的东西
fn serve(ep: *Endpoint, h: Handler, req: *Request) void {
    h.request(req);
    if (!req.replied) {
        if (req.canceled) {
            req.fail(request_cancelled, "request cancelled") catch {};
        } else {
            req.fail(internal_error, "the request got no reply") catch {};
        }
    }
    ep.forget(req);
    req.arena.deinit();
    mem.destroy(ep.a, req.arena);
    mem.destroy(ep.a, req);
}

fn write_reply(w: io.Writer, id: json.Raw, result: $T, opts: json.Options) io.Error!void {
    w.write("{\"jsonrpc\":\"2.0\",\"id\":") catch |cause| return cause;
    w.write(id.text) catch |cause| return cause;
    w.write(",\"result\":") catch |cause| return cause;
    json.write_with(w, result, opts) catch |cause| return cause;
    return w.write("}");
}

fn write_error_data(w: io.Writer, id: json.Raw, code: i64, message: []const u8, data: $D, opts: json.Options) io.Error!void {
    w.write("{\"jsonrpc\":\"2.0\",\"id\":") catch |cause| return cause;
    w.write(id.text) catch |cause| return cause;
    w.print($",\"error\":{{\"code\":{code},\"message\":") catch |cause| return cause;
    json.write_string(w, message) catch |cause| return cause;
    w.write(",\"data\":") catch |cause| return cause;
    json.write_with(w, data, opts) catch |cause| return cause;
    return w.write("}}");
}

fn write_error(w: io.Writer, id: json.Raw, code: i64, message: []const u8) io.Error!void {
    w.write("{\"jsonrpc\":\"2.0\",\"id\":") catch |cause| return cause;
    w.write(id.text) catch |cause| return cause;
    w.print($",\"error\":{{\"code\":{code},\"message\":") catch |cause| return cause;
    json.write_string(w, message) catch |cause| return cause;
    return w.write("}}");
}

// 请求（id 不空）或通知
fn write_call(w: io.Writer, id: ?i64, method: []const u8, params: $P, opts: json.Options) io.Error!void {
    w.write("{\"jsonrpc\":\"2.0\",") catch |cause| return cause;
    if (id) |n| (w.print($"\"id\":{n},") catch |cause| return cause);
    w.write("\"method\":") catch |cause| return cause;
    json.write_string(w, method) catch |cause| return cause;
    w.write(",\"params\":") catch |cause| return cause;
    json.write_with(w, params, opts) catch |cause| return cause;
    return w.write("}");
}

import std.core.testing;

const Add = struct {
    a: i64,
    b: i64,
};

const Log = struct {
    text: []const u8,
};

// 测试用的服务器：add 回两个数的和，log 通知记下文字
const Calc = struct {
    logged: [32]u8 = undefined,
    logged_len: usize = 0,

    pub fn request(self: *Calc, req: *Request) void {
        _ = self;
        if (req.method() == "add") {
            if (req.params(Add)) |p| {
                req.reply(p.a + p.b) catch {};
            } else |_| {
                req.fail(invalid_params, "add takes a and b") catch {};
            }
        } else {
            req.fail(method_not_found, "no such method") catch {};
        }
    }

    pub fn notification(self: *Calc, msg: *const Message) void {
        const p = msg.params(Log) catch return;
        const n = #min(p.text.len, self.logged.len);
        mem.copy(self.logged[0..n], p.text[0..n]);
        self.logged_len = n;
    }
};

const Seen = struct {
    id: json.Value,
    result: ?json.Value = null,
    error_: ?ErrorObject = null,
};

test "分发：请求的结果、参数不对、没有这个方法、坏的 JSON、形状不对；通知按顺序处理" {
    const a = testing.allocator();
    const fs = io.blocking();
    var input: List(u8) = .{};
    var iw = io.ListWriter{ .list = &input, .a };
    framing.write(iw.writer(), .content_length, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"add\",\"params\":{\"a\":2,\"b\":3}}") catch |cause| { input.deinit(a); return cause; };
    framing.write(iw.writer(), .content_length, "{\"jsonrpc\":\"2.0\",\"method\":\"log\",\"params\":{\"text\":\"hi\"}}") catch |cause| { input.deinit(a); return cause; };
    framing.write(iw.writer(), .content_length, "{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"method\":\"nope\"}") catch |cause| { input.deinit(a); return cause; };
    framing.write(iw.writer(), .content_length, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"add\",\"params\":{\"a\":1}}") catch |cause| { input.deinit(a); return cause; };
    framing.write(iw.writer(), .content_length, "{not json") catch |cause| { input.deinit(a); return cause; };
    framing.write(iw.writer(), .content_length, "[1,2]") catch |cause| { input.deinit(a); return cause; };
    var src = io.BytesReader.init(input.items);
    var output: List(u8) = .{};
    var ow = io.ListWriter{ .list = &output, .a };
    var calc = Calc{};
    var ep = Endpoint.init(fs, a, src.reader(), ow.writer(), .content_length);
    ep.run(&calc as Handler) catch |cause| { ep.deinit(); output.deinit(a); input.deinit(a); return cause; };
    #expect(calc.logged[0..calc.logged_len] == "hi") catch |cause| { ep.deinit(); output.deinit(a); input.deinit(a); return cause; };

    var arena = mem.Arena.init(a);
    const al = arena.allocator();
    var back = io.BytesReader.init(output.items);
    var r = framing.Reader{ .r = back.reader() };
    const failed_with: ?anyerror = finish: {
        var sum: i64 = 0;
        var codes: [8]i64 = undefined;
        var ncodes: usize = 0;
        while (r.next(a, .content_length) catch |cause| break :finish cause) |body| {
            const s = json.parse(Seen, al, body, .{}) catch |cause| break :finish cause;
            if (s.result) |res| sum += res.integer;
            if (s.error_) |e| {
                codes[ncodes] = e.code;
                ncodes += 1;
            }
        }
        #expect(sum == 5) catch |cause| break :finish cause;
        #expect(ncodes == 4) catch |cause| break :finish cause;
        var want = [_]bool{ false, false, false, false };
        for (codes[0..ncodes]) |c| {
            if (c == method_not_found) want[0] = true;
            if (c == invalid_params) want[1] = true;
            if (c == parse_error) want[2] = true;
            if (c == invalid_request) want[3] = true;
        }
        #expect(want[0] and want[1] and want[2] and want[3]) catch |cause| break :finish cause;
        break :finish null;
    };
    r.deinit(a);
    arena.deinit();
    ep.deinit();
    output.deinit(a);
    input.deinit(a);
    if (failed_with) |failure| return failure;
}

// 测 call 用的对面：收到 double 的请求就把参数翻倍回过来（写进 back，ep 从 back 读）
const Echo = struct {
    fs: io.Io,
    a: mem.Allocator,
    back: *io.Queue([]u8),
    pending: List(u8) = .{},

    pub fn write(self: *Echo, bytes: []const u8) io.Error!void {
        self.pending.append_slice(self.a, bytes) catch return error.out_of_memory;
        var src = io.BytesReader.init(self.pending.items);
        var r = framing.Reader{ .r = src.reader() };
        const body = (r.next(self.a, .content_length) catch { r.deinit(self.a); return; }) orelse { r.deinit(self.a); return; }; // 一条还没写完
        var arena = mem.Arena.init(self.a);
        const failed_with: ?io.Error = finish: {
            const req = json.parse(EchoRequest, arena.allocator(), body, .{}) catch break :finish error.write_failed;
            var out: List(u8) = .{};
            var ow = io.ListWriter{ .list = &out, .a = self.a };
            if (req.method == "double") {
                framing.write(ow.writer(), .content_length, fmt.alloc_print(arena.allocator(), $"{{\"jsonrpc\":\"2.0\",\"id\":{req.id},\"result\":{req.params * 2}}}") catch break :finish error.out_of_memory) catch {};
            } else {
                framing.write(ow.writer(), .content_length, fmt.alloc_print(arena.allocator(), $"{{\"jsonrpc\":\"2.0\",\"id\":{req.id},\"error\":{{\"code\":-32601,\"message\":\"nope\"}}}}") catch break :finish error.out_of_memory) catch {};
            }
            self.pending.clear();
            const chunk = out.to_owned_slice(self.a) catch break :finish error.out_of_memory;
            self.back.put(self.fs, chunk) catch {};
            break :finish null;
        };
        arena.deinit();
        r.deinit(self.a);
        if (failed_with) |failure| return failure;
    }
};

const EchoRequest = struct {
    id: i64,
    method: []const u8,
    params: i64 = 0,
};

// 从队列里一块一块读（队列关了就是读完了）
const QueueReader = struct {
    fs: io.Io,
    a: mem.Allocator,
    q: *io.Queue([]u8),
    cur: []u8 = &.{},
    at: usize = 0,

    pub fn read(self: *QueueReader, buf: []u8) io.Error!usize {
        if (self.at == self.cur.len) {
            if (self.cur.len > 0) mem.free(self.a, self.cur);
            self.cur = &.{};
            self.at = 0;
            self.cur = self.q.get(self.fs) orelse return 0;
        }
        const n = #min(buf.len, self.cur.len - self.at);
        mem.copy(buf[0..n], self.cur[self.at .. self.at + n]);
        self.at += n;
        return n;
    }
};

fn run_ep(ep: *Endpoint, h: Handler) void {
    ep.run(h) catch {};
}

test "call：发请求等回复（结果和对面的错误）；call_detached 不等，回复丢掉" {
    const a = testing.allocator();
    const fs = io.blocking();
    var q = io.Queue([]u8).init(a, 16) catch |cause| return cause;
    var echo = Echo{ .fs, .a, .back = &q };
    var qr = QueueReader{ .fs, .a, .q = &q };
    var calc = Calc{};
    var ep = Endpoint.init(fs, a, &qr as io.Reader, &echo as io.Writer, .content_length);
    const failed_with: ?anyerror = finish: {
        var g = io.Group.init(fs, a);
        g.spawn(run_ep, .{ &ep, &calc as Handler }) catch |cause| break :finish cause;
        const r1 = ep.call(a, "double", 21 as i64, i64) catch |cause| break :finish cause;
        #expect(r1 == .ok and r1.ok == 42) catch |cause| break :finish cause;
        const r2 = ep.call(a, "triple", 1 as i64, i64) catch |cause| break :finish cause;
        #expect(r2 == .err and r2.err.code == method_not_found) catch |cause| break :finish cause;
        if (r2 == .err) mem.free(a, r2.err.message);
        ep.call_detached("double", 5 as i64) catch |cause| break :finish cause; // 回复到了丢掉，不打乱后面的
        const r3 = ep.call(a, "double", 7 as i64, i64) catch |cause| break :finish cause;
        #expect(r3 == .ok and r3.ok == 14) catch |cause| break :finish cause;
        q.close(fs);
        g.wait();
        break :finish null;
    };
    ep.deinit();
    echo.pending.deinit(a);
    q.deinit(a);
    if (failed_with) |failure| return failure;
}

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
import std.core.time;
import std.core.fmt;
import std.core.json;
import std.core.collections.{RawList, HashMap};
import .framing;

// 标准的错误码（JSON-RPC 2.0；request_cancelled 是 LSP 加的）
pub const parse_error: i64 = -32700;
pub const invalid_request: i64 = -32600;
pub const method_not_found: i64 = -32601;
pub const invalid_params: i64 = -32602;
pub const internal_error: i64 = -32603;
pub const request_cancelled: i64 = -32800;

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

    pub fn params(self: *const Message, T: type) !T {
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

    pub fn params(self: *const Request, T: type) !T {
        return self.msg.params(T);
    }

    // 读参数；不对时回 invalid_params（说出错的地方：wrong_type at $.position.line）、给 null
    pub fn params_or_fail(self: *Request, T: type) ?T {
        var d = json.Diagnostic{};
        const text = if (self.msg.params_raw) |p| p.text else "null";
        if (json.parse_diag(T, self.msg.a, text, self.msg.opts, &d)) |v| {
            return v;
        } else |e| {
            const why = fmt.alloc_print(self.msg.a, $"invalid params: {#error_name(e)} at {d.path()}");
            self.fail(invalid_params, why) catch {};
            return null;
        }
    }

    // 回结果（json.write 写得出的任何值）
    pub fn reply(self: *Request, result: $T) !void {
        self.replied = true;
        var body: RawList(u8) = .{};
        defer body.deinit(self.ep.a);
        var w = io.ListWriter{ .list = &body, .a = self.ep.a };
        write_reply(w.writer(), self.id, result, self.ep.json) catch return error.out_of_memory;
        return self.ep.send(body.items);
    }

    // 回错误
    pub fn fail(self: *Request, code: i64, message: []const u8) !void {
        self.replied = true;
        return self.ep.send_error(self.id, code, message);
    }

    // 回错误，带 data（json.write 写得出的任何值，按 ep.json 写）
    pub fn fail_with(self: *Request, code: i64, message: []const u8, data: $D) !void {
        self.replied = true;
        var body: RawList(u8) = .{};
        defer body.deinit(self.ep.a);
        var w = io.ListWriter{ .list = &body, .a = self.ep.a };
        write_error_data(w.writer(), self.id, code, message, data, self.ep.json) catch return error.out_of_memory;
        return self.ep.send(body.items);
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
    lost: bool = false, // 对面断了，不会有回复了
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
    @align(8) next_id: i64 = 1,
    stopping: u32 = 0,        // stop() 设上：读的循环处理完这一条就停
    closed: bool = false, // 读的循环结束了（state_lock）：再发请求等不到回复
    patience: ?time.Duration = null, // call 最多等这么久；到了是 error.timed_out，并且告诉对面不要了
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
    pub fn run(self: *Endpoint, h: Handler) !void {
        self.lost(false);
        defer { // 先放掉等回复的：请求的任务里可能正等着对面答，不放的话下面就一直等它
            self.lost(true);
            self.group.wait();
        }
        while (#atomic_load(&self.stopping, .acquire) == 0)
            try self.dispatch(h, (try self.reader.next(self.a, self.kind)) ?? break);
    }

    // 读的循环结束了：等着回复的都放掉，给 error.disconnected
    fn lost(self: *Endpoint, yes: bool) void {
        var g = self.state_lock.lock(self.fs);
        defer g.deinit();
        self.closed = yes;
        if (!yes) return;
        for e in self.pending { // 正好不想等了的（give_up）要先拿到锁：看见登记没了，再等 done，不会提前把 wt 收了
            e.value.lost = true;
            e.value.done.set(self.fs);
        }
        self.pending.clear();
    }

    // 不再读（在处理函数里调：处理完这一条就停）
    pub fn stop(self: *Endpoint) void {
        #atomic_store(&self.stopping, 1, .release);
    }

    // 发通知
    pub fn notify(self: *Endpoint, method: []const u8, params: $P) !void {
        var body: RawList(u8) = .{};
        defer body.deinit(self.a);
        var w = io.ListWriter{ .list = &body, .a = self.a };
        write_call(w.writer(), null, method, params, self.json) catch return error.out_of_memory;
        return self.send(body.items);
    }

    // 发请求、等回复：结果按 R 解析，从 a 分配。对面断了是 error.disconnected，等过了 patience 是 error.timed_out
    pub fn call(self: *Endpoint, a: mem.Allocator, method: []const u8, params: $P, R: type) !Reply(R) {
        var wt = Waiter{};
        const id = #atomic_rmw(&self.next_id, .add, 1, .acq_rel);
        var g = self.state_lock.lock(self.fs);
        const gone = self.closed;
        if (!gone) self.pending.put(self.a, id, &wt);
        g.deinit();
        if (gone) return error.disconnected;
        var body: RawList(u8) = .{};
        defer body.deinit(self.a);
        var w = io.ListWriter{ .list = &body, .a = self.a };
        write_call(w.writer(), id, method, params, self.json) catch return error.out_of_memory;
        defer mem.free(self.a, wt.result);
        defer mem.free(self.a, wt.message);
        self.send(body.items) catch |e| { self.give_up(id, &wt); return e; };
        self.wait_for(&wt) catch |e| {
            self.give_up(id, &wt);
            if (e == error.timed_out) self.notify(self.cancel_method, .{ .id }) catch {};
            return e;
        };
        if (wt.lost) return error.disconnected;
        if (wt.code) |code| {
            const msg = mem.dupe(a, u8, wt.message);
            return .{ .err = .{ .code, .message = msg } };
        }
        const value = json.parse(R, a, wt.result, self.json) catch return error.bad_result;
        return .{ .ok = value };
    }

    fn wait_for(self: *Endpoint, wt: *Waiter) !void {
        const most = self.patience ?? return wt.done.wait(self.fs);
        if (!try wt.done.wait_timeout(self.fs, most)) return error.timed_out;
    }

    // 不等了：拿掉登记（wt 在栈上）。已经有人拿着它在填的，等它填完
    fn give_up(self: *Endpoint, id: i64, wt: *Waiter) void {
        var held = self.state_lock.lock(self.fs);
        const mine = self.pending.remove(id) != null;
        held.deinit();
        if (!mine) wt.done.wait_uncancelable(self.fs);
    }

    // 发请求、不等回复（回复到了丢掉）：通知在读的循环里处理，在那里调 call 等不到回复（回复也要这个循环来读），
    // 不关心结果的请求（LSP 的 client/registerCapability 这类）用这个
    pub fn call_detached(self: *Endpoint, method: []const u8, params: $P) !void {
        const id = #atomic_rmw(&self.next_id, .add, 1, .acq_rel);
        var body: RawList(u8) = .{};
        defer body.deinit(self.a);
        var w = io.ListWriter{ .list = &body, .a = self.a };
        write_call(w.writer(), id, method, params, self.json) catch return error.out_of_memory;
        return self.send(body.items);
    }

    // 一条消息：请求交给任务，通知就地处理，回复配上等它的 call
    fn dispatch(self: *Endpoint, h: Handler, body: []const u8) !void {
        const arena = mem.create(self.a, mem.Arena);
        arena.* = mem.Arena.init(self.a);
        var handed = false; // 交给请求的任务了：任务做完再放
        defer {
            if (!handed) {
                arena.deinit();
                mem.destroy(self.a, arena);
            }
        }

        const al = arena.allocator();
        var env: Envelope = undefined;
        if (json.parse(Envelope, al, body, .{})) |v| {
            env = v;
        } else |e| {
            const shape = e == error.wrong_type or e == error.missing_field;
            return self.send_error(
                .{ .text = "null" },
                if (shape) invalid_request else parse_error,
                if (shape) "invalid request" else "parse error"
            );
        }
        if (env.method) |method| {
            const msg = Message{ .method, .params_raw = env.params, .a = al, .opts = self.json };
            if (env.id) |id| {
                const req = mem.create(self.a, Request);
                req.* = .{ .msg, .id, .ep = self, .arena };
                if (h.in_order(method)) { // 就地按顺序处理（serve 放掉这条消息的东西）
                    req.in_order = true;
                    handed = true;
                    serve(self, h, req);
                    return;
                }
                // 拿着 state_lock 起任务、记票：阻塞版的线程马上就跑，它做完以前要先拿这把锁（forget），req 不会在记票之前被放掉
                var g = self.state_lock.lock(self.fs);
                defer g.deinit();
                self.running.put(self.a, id.text, req);
                if (self.group.spawn_unit(serve, .{ self, h, req })) |t| {
                    req.ticket = t;
                    handed = true;
                } else |e| {
                    self.running.remove(id.text);
                    mem.destroy(self.a, req);
                    return if (e == error.out_of_memory) error.out_of_memory else error.system_resources;
                }
                return;
            }
            if (method == self.cancel_method) return self.cancel_from(&msg);
            h.notification(&msg);
            return;
        }
        const id = env.id;
        if (id == null) return; // 没有 id 也没有方法：不认识的，不回
        const n = fmt.parse_int(i64, id.text, 10) catch return; // 不是我们发的 id
        var waiter: ?*Waiter = null;
        var g = self.state_lock.lock(self.fs);
        waiter = self.pending.remove(n);
        g.deinit();
        const wt = waiter;
        if (wt == null) return;
        if (env.error_) |eo| {
            wt.code = eo.code;
            wt.message = mem.dupe(self.a, u8, eo.message);
        } else {
            const text = if (env.result) |r| r.text else "null";
            wt.result = mem.dupe(self.a, u8, text);
        }
        wt.done.set(self.fs);
    }

    // 对面取消一个还在跑的请求：标上 canceled，事件版再停它的任务
    fn cancel_from(self: *Endpoint, msg: *const Message) void {
        const p = msg.params(CancelParams) catch return;
        const target = p.id ?? p.request_id ?? return;
        var g = self.state_lock.lock(self.fs);
        defer g.deinit();
        const req = self.running.get(target.text) ?? return;
        req.canceled = true;
        if (req.ticket) |t| self.group.cancel_unit(t);
    }

    fn forget(self: *Endpoint, req: *Request) void {
        var g = self.state_lock.lock(self.fs);
        self.running.remove(req.id.text);
        g.deinit();
    }

    // 发一条（几个任务同时回的时候排队写）
    fn send(self: *Endpoint, body: []const u8) !void {
        var g = self.write_lock.lock(self.fs);
        defer g.deinit();
        framing.write(self.w, self.kind, body) catch return error.write_failed;
    }

    fn send_error(self: *Endpoint, id: json.Raw, code: i64, message: []const u8) !void {
        var body: RawList(u8) = .{};
        defer body.deinit(self.a);
        var w = io.ListWriter{ .list = &body, .a = self.a };
        write_error(w.writer(), id, code, message) catch return error.out_of_memory;
        return self.send(body.items);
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

fn write_reply(w: io.Writer, id: json.Raw, result: $T, opts: json.Options) !void {
    try w.write("{\"jsonrpc\":\"2.0\",\"id\":");
    try w.write(id.text);
    try w.write(",\"result\":");
    try json.write_with(w, result, opts);
    return w.write("}");
}

fn write_error_data(w: io.Writer, id: json.Raw, code: i64, message: []const u8, data: $D, opts: json.Options) !void {
    try w.write("{\"jsonrpc\":\"2.0\",\"id\":");
    try w.write(id.text);
    try w.print($",\"error\":{{\"code\":{code},\"message\":");
    try json.write_string(w, message);
    try w.write(",\"data\":");
    try json.write_with(w, data, opts);
    return w.write("}}");
}

fn write_error(w: io.Writer, id: json.Raw, code: i64, message: []const u8) !void {
    try w.write("{\"jsonrpc\":\"2.0\",\"id\":");
    try w.write(id.text);
    try w.print($",\"error\":{{\"code\":{code},\"message\":");
    try json.write_string(w, message);
    return w.write("}}");
}

// 请求（id 不空）或通知
fn write_call(w: io.Writer, id: ?i64, method: []const u8, params: $P, opts: json.Options) !void {
    try w.write("{\"jsonrpc\":\"2.0\",");
    if (id != null) (try w.print($"\"id\":{id},"));
    try w.write("\"method\":");
    try json.write_string(w, method);
    try w.write(",\"params\":");
    try json.write_with(w, params, opts);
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
    var input: RawList(u8) = .{};
    defer input.deinit(a);
    var iw = io.ListWriter{ .list = &input, .a };
    try framing.write(
        iw.writer(), .content_length, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"add\",\"params\":{\"a\":2,\"b\":3}}"
    );
    try framing.write(
        iw.writer(), .content_length, "{\"jsonrpc\":\"2.0\",\"method\":\"log\",\"params\":{\"text\":\"hi\"}}"
    );
    try framing.write(iw.writer(), .content_length, "{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"method\":\"nope\"}");
    try framing.write(
        iw.writer(), .content_length, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"add\",\"params\":{\"a\":1}}"
    );
    try framing.write(iw.writer(), .content_length, "{not json");
    try framing.write(iw.writer(), .content_length, "[1,2]");
    var src = io.BytesReader.init(input.items);
    var output: RawList(u8) = .{};
    defer output.deinit(a);
    var ow = io.ListWriter{ .list = &output, .a };
    var calc = Calc{};
    var ep = Endpoint.init(fs, a, src.reader(), ow.writer(), .content_length);
    defer ep.deinit();
    try ep.run(&calc as Handler);
    try #expect(calc.logged[0..calc.logged_len] == "hi");

    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var back = io.BytesReader.init(output.items);
    var r = framing.Reader{ .r = back.reader() };
    defer r.deinit(a);
    var sum: i64 = 0;
    var codes: [8]i64 = undefined;
    var ncodes: usize = 0;
    while (try r.next(a, .content_length)) |body| {
        const s = try json.parse(Seen, al, body, .{});
        if (s.result) |res| sum += res.integer;
        if (s.error_) |e| {
            codes[ncodes] = e.code;
            ncodes += 1;
        }
    }
    try #expect(sum == 5);
    try #expect(ncodes == 4);
    var want = [_]bool{ false, false, false, false };
    for c in codes[0..ncodes] {
        if (c == method_not_found) want[0] = true;
        if (c == invalid_params) want[1] = true;
        if (c == parse_error) want[2] = true;
        if (c == invalid_request) want[3] = true;
    }
    try #expect(want[0] and want[1] and want[2] and want[3]);
}

// 测 call 用的对面：收到 double 的请求就把参数翻倍回过来（写进 back，ep 从 back 读）
const Echo = struct {
    fs: io.Io,
    a: mem.Allocator,
    back: *io.Queue([]u8),
    pending: RawList(u8) = .{},

    pub fn write(self: *Echo, bytes: []const u8) !void {
        self.pending.append_slice(self.a, bytes);
        var src = io.BytesReader.init(self.pending.items);
        var r = framing.Reader{ .r = src.reader() };
        defer r.deinit(self.a);
        const body = (r.next(self.a, .content_length) catch return);
        if (body == null) return; // 一条还没写完
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        const req = json.parse(EchoRequest, arena.allocator(), body, .{}) catch return error.write_failed;
        var out: RawList(u8) = .{};
        var ow = io.ListWriter{ .list = &out, .a = self.a };
        if (req.method == "double") {
            framing.write(
                ow.writer(), .content_length,
                fmt.alloc_print(
                    arena.allocator(), $"{{\"jsonrpc\":\"2.0\",\"id\":{req.id},\"result\":{req.params * 2}}}"
                )
            ) catch {};
        } else {
            framing.write(
                ow.writer(), .content_length,
                fmt.alloc_print(
                    arena.allocator(),
                    $"{{\"jsonrpc\":\"2.0\",\"id\":{req.id},\"error\":{{\"code\":-32601,\"message\":\"nope\"}}}}"
                )
            ) catch {};
        }
        self.pending.clear();
        const chunk = out.to_owned_slice(self.a);
        self.back.put(self.fs, chunk) catch {};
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

    pub fn read(self: *QueueReader, buf: []u8) !usize {
        if (self.at == self.cur.len) {
            if (self.cur.len > 0) mem.free(self.a, self.cur);
            self.cur = &.{};
            self.at = 0;
            self.cur = self.q.get(self.fs) ?? return 0;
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
    var q = io.Queue([]u8).init(a, 16);
    defer q.deinit(a);
    var echo = Echo{ .fs, .a, .back = &q };
    defer echo.pending.deinit(a);
    var qr = QueueReader{ .fs, .a, .q = &q };
    var calc = Calc{};
    var ep = Endpoint.init(fs, a, &qr as io.Reader, &echo as io.Writer, .content_length);
    defer ep.deinit();
    var g = io.Group.init(fs, a);
    try g.spawn(run_ep, .{ &ep, &calc as Handler });
    const r1 = try ep.call(a, "double", 21 as i64, i64);
    try #expect(r1 == .ok and r1.ok == 42);
    const r2 = try ep.call(a, "triple", 1 as i64, i64);
    try #expect(r2 == .err and r2.err.code == method_not_found);
    if (r2 == .err) mem.free(a, r2.err.message);
    try ep.call_detached("double", 5 as i64); // 回复到了丢掉，不打乱后面的
    const r3 = try ep.call(a, "double", 7 as i64, i64);
    try #expect(r3 == .ok and r3.ok == 14);
    q.close(fs);
    g.wait();
}

test "对面断了：等着回复的马上放掉，之后再问也不等；等过了 patience 就不等了，告诉对面一声" {
    const a = testing.allocator();
    const fs = io.blocking();
    var q = io.Queue([]u8).init(a, 16);
    defer q.deinit(a);
    var qr = QueueReader{ .fs, .a, .q = &q };
    var sent: RawList(u8) = .{};
    defer sent.deinit(a);
    var w = io.ListWriter{ .list = &sent, .a }; // 没人听
    var calc = Calc{};
    var ep = Endpoint.init(fs, a, &qr as io.Reader, w.writer(), .content_length);
    defer ep.deinit();
    ep.patience = .from_ms(20);
    try #expect_error(error.timed_out, ep.call(a, "slow", 1 as i64, i64));
    try #expect(sent.items.contains("$/cancelRequest") and sent.items.contains("{\"id\":1}"));

    ep.patience = null;
    var g = io.Group.init(fs, a);
    var got: ?anyerror = null;
    try g.spawn(ask, .{ &ep, &got });
    while (!sent.items.contains("never")) thread_pause();
    q.close(fs); // 这一头断了
    run_ep(&ep, &calc as Handler);
    g.wait();
    try #expect(got == error.disconnected);
    try #expect_error(error.disconnected, ep.call(a, "late", 1 as i64, i64));
}

fn ask(ep: *Endpoint, got: *?anyerror) void {
    _ = ep.call(testing.allocator(), "never", 1 as i64, i64) catch |e| { got.* = e; return; };
}

fn thread_pause() void { io.blocking().sleep(.from_ms(1)) catch {}; }

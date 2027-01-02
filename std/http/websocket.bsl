//*
WebSocket（RFC 6455）：握手以后的帧（文字 / 二进制的消息、分片、ping / pong、关闭）。客户端发的帧要加掩码、服务器发的不加；
收到 ping 自动回 pong，收到关闭回一个关闭；文字的消息查 UTF-8；消息比 max_message 大就报错（不无限地攒）。
发的几个协程（线程）能一起来，一帧帧排着写（2026-12-28；以前自动回的 pong 会插进正在发的那一帧中间）；收只能一个。
对面连着、就是不收：服务器这头发一次最多等 Options.stall（60 秒），到了就断；发给很多人时给每人一个有界的 io.Queue，满了就
abort() 那一个——马上断，它的 receive、send 立刻回来（道别的 close 这时也发不出去）。
握手：客户端 Client.websocket(url, …)（ws:// / wss://），服务器 Request.websocket(…)（从 http.Server 的请求升级）。

    var ws = try client.websocket("wss://example.com/chat", .{});
    // 用完后调用 ws.deinit()，提前返回也要释放。
    try ws.send_text("hello");
    while (try ws.receive()) |msg| {
        // 用完后调用 msg.deinit()，提前返回也要释放。
        …
    }
*//

import std.io;
import std.core.mem;
import std.core.text;
import std.core.base64;
import std.core.collections.{List, RawList};
import std.crypto;

// 会返回的错误：
//   error.handshake_failed：对面不是 WebSocket、Sec-WebSocket-Accept 不对
//   error.protocol_error：帧写错了（保留位、控制帧太长 / 分片、掩码不对、操作码不认）
//   error.message_too_large
//   error.bad_utf8：文字消息不是 UTF-8
//   error.closed：已经关了还发
//   error.read_failed
//   error.write_failed
//   error.out_of_memory

pub const Kind = enum { text, binary };

pub const Message = struct {
    kind: Kind,
    data: []u8,
    a: mem.Allocator, // data 从它分配（WebSocket 的）

    @arena // 只放内存
    pub fn deinit(self: *const Message) void {
        mem.free(self.a, self.data);
    }
};

const guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

// Sec-WebSocket-Accept：base64(SHA-1(key ++ GUID))，写进 out（28 个字节）
pub fn accept_key(out: *[28]u8, key: []const u8) []const u8 {
    var h = crypto.Sha1.init();
    h.update(key);
    h.update(guid);
    const d = h.final();
    return base64.encode(out, &d);
}

@also_called("Conn", "Connection", "Client", "Stream", "Socket", "WebSocketConn", "Ws")
pub const WebSocket = struct {
    a: mem.Allocator,
    r: io.Reader,
    w: io.Writer,
    client: bool, // 客户端：发的帧加掩码，收的帧不能有掩码
    max_message: usize = 16 << 20,
    close_code: ?u16 = null, // 对面关的时候给的码（1000 是正常）
    sent_close: bool = false,
    got_close: bool = false,
    on_deinit: ?OnDeinit = null, // 客户端：放掉底下的连接
    fs: ?io.Io = null, // 连接跑在哪个 Io 上（Client.websocket、http.serve 给）：几个协程一起发时在它上面等
    pending: RawList(u8) = .{}, // 拼好、还没写出去的帧
    conn: ?*io.Stream(io.TcpStream) = null, // 底下的连接（Client.websocket、http.serve 给）：abort 断它
    sending: io.Mutex = .{}, // 一帧写完才写下一帧：收的那个协程回 pong 的时候，发的那个可能正写到一半

    pub fn deinit(self: *WebSocket) void {
        self.pending.deinit(self.a);
        if (self.on_deinit) |d| d.f(d.ctx);
    }

    /// 发一条文字。more：后面马上还有，先攒着，和后面的一次写出去（队列里积了好几条时）；最后一条不写 more，或者末了 flush——
    /// 去 receive 以前也会替你写出去，不会两头都等着
    pub fn send_text(self: *WebSocket, data: []const u8, more: bool = false) !void {
        return self.send_frame(1, data, more);
    }

    pub fn send_binary(self: *WebSocket, data: []const u8, more: bool = false) !void {
        return self.send_frame(2, data, more);
    }

    pub fn ping(self: *WebSocket, data: []const u8) !void {
        if (data.len > 125) return error.protocol_error;
        return self.send_frame(9, data);
    }

    /// 发关闭（code 1000 是正常；reason 最多 123 个字节），之后不能再发；receive 读到对面的关闭给 null
    pub fn close(self: *WebSocket, code: u16 = 1000, reason: []const u8 = "") !void {
        if (self.sent_close) return;
        var body: [125]u8 = undefined;
        body[0] = #trunc(u8, code >> 8);
        body[1] = #trunc(u8, code);
        const n = #min(reason.len, 123);
        mem.copy(body[2 .. 2 + n], reason[0..n]);
        try self.send_frame(8, body[0 .. 2 + n]);
    }

    /// 马上断开，不说再见：对面一直不收、太久没有动静的（体面地走是 close）。别的协程正等着的 receive、send 立刻回来；自己还要 deinit
    @also_called("terminate", "kill", "force_close", "disconnect", "destroy", "drop")
    pub fn abort(self: *WebSocket) void {
        self.sent_close = true; // 往后再发是 closed
        if (self.conn) |c| c.abort();
    }

    // 写一半出了错（对面不收、断了）：后面的帧接不上了，这个连接就算完，等着收的也别等
    fn put(self: *WebSocket, data: []const u8) !void {
        errdefer self.abort();
        self.w.write(data) catch return error.write_failed;
    }

    fn push_out(self: *WebSocket) !void {
        errdefer self.abort();
        self.w.flush() catch return error.write_failed;
    }

    fn send_frame(self: *WebSocket, opcode: u8, data: []const u8, more: bool = false) !void {
        var turn = if (self.fs) |fs| self.sending.lock(fs) else null;
        defer if (turn) |*g| g.deinit();
        if (self.sent_close) return error.closed;
        if (opcode == 8) self.sent_close = true;
        const out = &self.pending;
        const mask_bit: u8 = if (self.client) 0x80 else 0;
        out.push(self.a, 0x80 | opcode);
        if (data.len < 126) {
            out.push(self.a, mask_bit | #trunc(u8, data.len));
        } else if (data.len <= 0xffff) {
            out.push(self.a, mask_bit | 126);
            out.append_int(self.a, u16, data.len as u16, .big);
        } else {
            out.push(self.a, mask_bit | 127);
            out.append_int(self.a, u64, data.len, .big);
        }
        var mask: [4]u8 = undefined;
        if (self.client) {
            crypto.random_bytes(&mask);
            out.append_slice(self.a, &mask);
        }
        // 头和正文拼在一起写：短消息只写一次（一次系统调用、一个包）；长的一段段写，拼的地方不会越长越大
        var i: usize = 0;
        while (true) {
            const n = #min((64 << 10) -| out.items.len, data.len - i);
            const at = out.items.len;
            out.append_slice(self.a, data[i .. i + n]);
            if (self.client) { for *c, k in out.items[at..], [i..) { c.* ^= mask[k & 3]; } }
            i += n;
            if (i == data.len and more) return;
            defer out.clear();
            try self.put(out.items);
            if (i == data.len) break;
        }
        try self.push_out();
    }

    /// 把 more 攒着的写出去
    pub fn flush(self: *WebSocket) !void {
        var turn = if (self.fs) |fs| self.sending.lock(fs) else null;
        defer if (turn) |*g| g.deinit();
        if (self.pending.items.len == 0) return;
        defer self.pending.clear();
        try self.put(self.pending.items);
        try self.push_out();
    }

    fn read_full(self: *WebSocket, out: []u8) !void {
        var got: usize = 0;
        while (got < out.len) {
            const n = self.r.read(out[got..]) catch return error.read_failed;
            if (n == 0) return error.read_failed;
            got += n;
        }
    }

    // 下一个消息（分片的拼起来）；对面关了是 null（已经回了关闭）。用完 deinit
    pub fn receive(self: *WebSocket) !?Message {
        if (self.got_close) return null;
        if (self.pending.items.len != 0) self.flush() catch {}; // 攒着没写出去的：对面在等它，这边再等对面就都不动了。写不出去的下面读时会知道
        var data: RawList(u8) = .{};
        defer data.deinit(self.a); // 成功时 to_owned_slice 拿走了
        var kind: ?Kind = null;
        while (true) {
            var head: [2]u8 = undefined;
            try self.read_full(&head);
            const fin = head[0] & 0x80 != 0;
            if (head[0] & 0x70 != 0) return error.protocol_error; // 保留位（没谈扩展）
            const opcode = head[0] & 0x0f;
            const masked = head[1] & 0x80 != 0;
            if (masked == self.client) return error.protocol_error; // 客户端发的要有掩码、服务器发的不能有
            var len: u64 = head[1] & 0x7f;
            if (len == 126) {
                var b: [2]u8 = undefined;
                try self.read_full(&b);
                len = (b[0] as u64) << 8 | b[1];
                if (len < 126) return error.protocol_error;
            } else if (len == 127) {
                var b: [8]u8 = undefined;
                try self.read_full(&b);
                len = 0;
                for x in b { len = len << 8 | x; }
                if (len <= 0xffff or len >> 63 != 0) return error.protocol_error;
            }
            var mask: [4]u8 = .{ 0, 0, 0, 0 };
            if (masked) try self.read_full(&mask);
            if (opcode >= 8) {
                // 控制帧：不分片、最多 125 个字节，可以夹在一个消息的分片中间
                if (!fin or len > 125) return error.protocol_error;
                var body: [125]u8 = undefined;
                const b = body[0 .. (len as usize)];
                try self.read_full(b);
                for i in [0..b.len) { b[i] ^= mask[i & 3]; }
                if (opcode == 9) {
                    if (!self.sent_close) try self.send_frame(10, b);
                } else if (opcode == 8) {
                    if (b.len == 1) return error.protocol_error;
                    self.close_code = if (b.len >= 2) (b[0] as u16) << 8 | b[1] else 1005;
                    self.got_close = true;
                    if (!self.sent_close) {
                        const code = self.close_code ?? 1000;
                        self.close(if (code == 1005) 1000 else code, "") catch {};
                    }
                    return null;
                } else if (opcode != 10) {
                    return error.protocol_error;
                }
                continue;
            }
            // 数据帧：第一片是文字 / 二进制，后面的是续片（0）
            if (opcode == 0) {
                if (kind == null) return error.protocol_error;
            } else if (opcode == 1 or opcode == 2) {
                if (kind != null) return error.protocol_error;
                kind = if (opcode == 1) .text else .binary;
            } else {
                return error.protocol_error;
            }
            if (len > self.max_message - data.items.len) return error.message_too_large;
            const start = data.items.len;
            data.ensure_capacity(self.a, start + (len as usize));
            data.items = data.items.ptr[0 .. start + (len as usize)];
            try self.read_full(data.items[start..]);
            if (masked) {
                for i in [start..data.items.len) { data.items[i] ^= mask[(i - start) & 3]; }
            }
            if (fin) break;
        }
        if (kind.! == .text and text.first_invalid(data.items) != null) return error.bad_utf8;
        return .{ .kind = kind.!, .data = data.to_owned_slice(self.a), .a = self.a };
    }
};

pub const OnDeinit = struct {
    ctx: *anyopaque,
    f: *fn (*anyopaque) void,
};

// ---------------------------------------------------------------- 测试

import std.core.testing;

// 服务器一边收手写的帧：分片的文字消息中间夹一个 ping（要回 pong）、掩码、16 位长度的二进制消息、关闭（要回关闭）
test "WebSocket 的帧：分片、夹在中间的 ping、掩码、16 位的长度、关闭；回的 pong 和关闭对" {
    const a = testing.allocator();
    var input = List(u8).init(a);
    defer input.deinit();
    const mask = [4]u8{ 1, 2, 3, 4 };
    // 第一片 "Hel"（文字、没完）
    input.append_slice(&.{ 0x01, 0x83, 1, 2, 3, 4 });
    for c, i in "Hel", [0..) { (input.push(c ^ mask[i & 3])); }
    // ping "p"
    input.append_slice(&.{ 0x89, 0x81, 1, 2, 3, 4, 'p' ^ 1 });
    // 最后一片 "lo"
    input.append_slice(&.{ 0x80, 0x82, 1, 2, 3, 4 });
    for c, i in "lo", [0..) { (input.push(c ^ mask[i & 3])); }
    // 300 个字节的二进制（16 位长度）
    input.append_slice(&.{ 0x82, 0x80 | 126, 0x01, 0x2c, 1, 2, 3, 4 });
    for i in [0..300) { (input.push(#trunc(u8, i) ^ mask[i & 3])); }
    // 关闭 1000
    input.append_slice(&.{ 0x88, 0x82, 1, 2, 3, 4, 0x03 ^ 1, 0xe8 ^ 2 });
    var src = io.BytesReader.init(input.items);
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    var w = io.ListWriter{ .list = &out, .a };
    var ws = WebSocket{ .a, .r = src.reader(), .w = w.writer(), .client = false };
    defer ws.deinit();
    const m1 = (try ws.receive()).!;
    defer m1.deinit();
    try #expect(m1.kind == .text and m1.data == "Hello");
    const m2 = (try ws.receive()).!;
    defer m2.deinit();
    try #expect(m2.kind == .binary and m2.data.len == 300 and m2.data[299] == #trunc(u8, 299));
    try #expect((try ws.receive()) == null and ws.close_code.! == 1000);
    // 回的：pong "p"、关闭 1000（服务器发的不加掩码）
    try #expect(out.items == "\x8a\x01p\x88\x02\x03\xe8");
}

test "WebSocket 的帧：客户端发的加掩码、64 位的长度；坏的帧报错" {
    const a = testing.allocator();
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    var w = io.ListWriter{ .list = &out, .a };
    var src = io.BytesReader.init("");
    var ws = WebSocket{ .a, .r = src.reader(), .w = w.writer(), .client = true };
    defer ws.deinit();
    var big = List(u8).init(a);
    defer big.deinit();
    for i in [0..70000) { (big.push(#trunc(u8, i * 7))); }
    try ws.send_binary(big.items);
    try #expect(out.items[0] == 0x82 and out.items[1] == 0x80 | 127 and out.items.len == 2 + 8 + 4 + 70000);
    // 服务器一边读回来一样
    var src2 = io.BytesReader.init(out.items);
    var out2: RawList(u8) = .{};
    defer out2.deinit(a);
    var w2 = io.ListWriter{ .list = &out2, .a };
    var server = WebSocket{ .a, .r = src2.reader(), .w = w2.writer(), .client = false };
    defer server.deinit();
    const m = (try server.receive()).!;
    defer m.deinit();
    try #expect(m.data == big.items);
    // 没加掩码的客户端帧、保留位、太长的控制帧、文字不是 UTF-8
    const bads = [_][]const u8{
        "\x81\x01a", "\xc1\x81\x00\x00\x00\x00a", "\x89\xfe\x00\x7e\x00\x00\x00\x00", "\x81\x81\x00\x00\x00\x00\xff"
    };
    for b in bads {
        var s3 = io.BytesReader.init(b);
        var ws3 = WebSocket{ .a, .r = s3.reader(), .w = w2.writer(), .client = false };
        defer ws3.deinit();
        try #expect(if (ws3.receive()) |_| false else |_| true);
    }
    var key_out: [28]u8 = undefined;
    try #expect(accept_key(&key_out, "dGhlIHNhbXBsZSBub25jZQ==") == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="); // RFC 6455 第 1.3 节的例子
}

// 数写了几次的 Writer：几条攒在一起时只写一次
test const Counted = struct {
    to: io.ListWriter,
    writes: u32 = 0,

    pub fn write(self: *Counted, bytes: []const u8) !void {
        self.writes += 1;
        return self.to.write(bytes);
    }

    pub fn flush(self: *Counted) !void { _ = self; }
};

test "more：后面还有的先攒着，一起写出去；读回来一条条的，长的照样分段写" {
    const a = testing.allocator();
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    var w = Counted{ .to = .{ .list = &out, .a } };
    var none = io.BytesReader.init("");
    var ws = WebSocket{ .a, .r = none.reader(), .w = &w as io.Writer, .client = true };
    defer ws.deinit();
    try ws.send_text("one", true);
    try ws.send_text("two", true);
    try #expect(w.writes == 0 and out.items.len == 0);
    try ws.send_text("three");
    try #expect(w.writes == 1);
    const long = mem.alloc(a, u8, 200_000);
    defer mem.free(a, long);
    long.fill('x');
    try ws.send_text(long);
    try #expect(w.writes in [4..5]);
    var src = io.BytesReader.init(out.items);
    var back: RawList(u8) = .{};
    defer back.deinit(a);
    var bw = io.ListWriter{ .list = &back, .a };
    var server = WebSocket{ .a, .r = src.reader(), .w = bw.writer(), .client = false };
    defer server.deinit();
    for want in [_][]const u8{ "one", "two", "three", long } {
        const m = (try server.receive()).!;
        defer m.deinit();
        try #expect(m.data == want);
    }
}

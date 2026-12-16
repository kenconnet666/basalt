//*
WebSocket（RFC 6455）：握手以后的帧（文字 / 二进制的消息、分片、ping / pong、关闭）。客户端发的帧要加掩码、服务器发的不加；
收到 ping 自动回 pong，收到关闭回一个关闭；文字的消息查 UTF-8；消息比 max_message 大就报错（不无限地攒）。
握手：客户端 Client.websocket(url, …)（ws:// / wss://），服务器 Request.websocket(…)（从 http.Server 的请求升级）。

    var ws = try client.websocket("wss://example.com/chat", .{});
    // 用完后调用 ws.deinit()，提前返回也要释放。
    try ws.send_text("hello");
    while (try ws.receive()) |msg| {
        // 用完后调用 msg.deinit(a)，提前返回也要释放。
        …
    }
*//

import std.io;
import std.core.mem;
import std.core.text;
import std.core.base64;
import std.core.collections.{List};
import std.crypto;

pub const Error = error{
    handshake_failed, // 对面不是 WebSocket、Sec-WebSocket-Accept 不对
    protocol_error, // 帧写错了（保留位、控制帧太长 / 分片、掩码不对、操作码不认）
    message_too_large,
    bad_utf8, // 文字消息不是 UTF-8
    closed, // 已经关了还发
    read_failed,
    write_failed,
    out_of_memory,
};

pub const Kind = enum { text, binary };

pub const Message = struct {
    kind: Kind,
    data: []u8, // 从 WebSocket 的分配器分配

    pub fn deinit(self: *const Message, a: mem.Allocator) void {
        mem.free(a, self.data);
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

    pub fn deinit(self: *WebSocket) void {
        if (self.on_deinit) |d| d.f(d.ctx);
    }

    pub fn send_text(self: *WebSocket, data: []const u8) Error!void {
        return self.send_frame(1, data);
    }

    pub fn send_binary(self: *WebSocket, data: []const u8) Error!void {
        return self.send_frame(2, data);
    }

    pub fn ping(self: *WebSocket, data: []const u8) Error!void {
        if (data.len > 125) return error.protocol_error;
        return self.send_frame(9, data);
    }

    // 发关闭（code 1000 是正常；reason 最多 123 个字节），之后不能再发；receive 读到对面的关闭给 null
    pub fn close(self: *WebSocket, code: u16, reason: []const u8) Error!void {
        if (self.sent_close) return;
        var body: [125]u8 = undefined;
        body[0] = #trunc(u8, code >> 8);
        body[1] = #trunc(u8, code);
        const n = #min(reason.len, 123);
        mem.copy(body[2 .. 2 + n], reason[0..n]);
        self.send_frame(8, body[0 .. 2 + n]) catch |err| return err;
        self.sent_close = true;
    }

    fn send_frame(self: *WebSocket, opcode: u8, data: []const u8) Error!void {
        if (self.sent_close) return error.closed;
        var head: [14]u8 = undefined;
        head[0] = 0x80 | opcode;
        const mask_bit: u8 = if (self.client) 0x80 else 0;
        var n: usize = 2;
        if (data.len < 126) {
            head[1] = mask_bit | #trunc(u8, data.len);
        } else if (data.len <= 0xffff) {
            head[1] = mask_bit | 126;
            head[2] = #trunc(u8, data.len >> 8);
            head[3] = #trunc(u8, data.len);
            n = 4;
        } else {
            head[1] = mask_bit | 127;
            for (0..8) |i| head[2 + i] = #trunc(u8, (data.len as u64) >> ((56 - 8 * i) as u6));
            n = 10;
        }
        var mask: [4]u8 = undefined;
        if (self.client) {
            crypto.random_bytes(&mask);
            mem.copy(head[n .. n + 4], &mask);
            n += 4;
        }
        self.w.write(head[0..n]) catch return error.write_failed;
        if (!self.client) {
            self.w.write(data) catch return error.write_failed;
        } else {
            var chunk: [4096]u8 = undefined;
            var i: usize = 0;
            while (i < data.len) {
                const m = #min(chunk.len, data.len - i);
                for (0..m) |k| chunk[k] = data[i + k] ^ mask[(i + k) & 3];
                self.w.write(chunk[0..m]) catch return error.write_failed;
                i += m;
            }
        }
        self.w.flush() catch return error.write_failed;
    }

    fn read_full(self: *WebSocket, out: []u8) Error!void {
        var got: usize = 0;
        while (got < out.len) {
            const n = self.r.read(out[got..]) catch return error.read_failed;
            if (n == 0) return error.read_failed;
            got += n;
        }
    }

    // 下一个消息（分片的拼起来）；对面关了是 null（已经回了关闭）。消息的字节从 self.a 分配，用完 deinit
    pub fn receive(self: *WebSocket) Error!?Message {
        if (self.got_close) return null;
        var data: List(u8) = .{};
        var kind: ?Kind = null;
        while (true) {
            var head: [2]u8 = undefined;
            self.read_full(&head) catch |err| { data.deinit(self.a); return err; };
            const fin = head[0] & 0x80 != 0;
            if (head[0] & 0x70 != 0) { data.deinit(self.a); return error.protocol_error; }; // 保留位（没谈扩展）
            const opcode = head[0] & 0x0f;
            const masked = head[1] & 0x80 != 0;
            if (masked == self.client) { data.deinit(self.a); return error.protocol_error; }; // 客户端发的要有掩码、服务器发的不能有
            var len: u64 = head[1] & 0x7f;
            if (len == 126) {
                var b: [2]u8 = undefined;
                self.read_full(&b) catch |err| { data.deinit(self.a); return err; };
                len = (b[0] as u64) << 8 | b[1];
                if (len < 126) { data.deinit(self.a); return error.protocol_error; };
            } else if (len == 127) {
                var b: [8]u8 = undefined;
                self.read_full(&b) catch |err| { data.deinit(self.a); return err; };
                len = 0;
                for (b) |x| len = len << 8 | x;
                if (len <= 0xffff or len >> 63 != 0) { data.deinit(self.a); return error.protocol_error; };
            }
            var mask: [4]u8 = .{ 0, 0, 0, 0 };
            if (masked) (self.read_full(&mask) catch |err| { data.deinit(self.a); return err; });
            if (opcode >= 8) {
                // 控制帧：不分片、最多 125 个字节，可以夹在一个消息的分片中间
                if (!fin or len > 125) { data.deinit(self.a); return error.protocol_error; };
                var body: [125]u8 = undefined;
                const b = body[0 .. (len as usize)];
                self.read_full(b) catch |err| { data.deinit(self.a); return err; };
                for (0..b.len) |i| b[i] ^= mask[i & 3];
                if (opcode == 9) {
                    if (!self.sent_close) (self.send_frame(10, b) catch |err| { data.deinit(self.a); return err; });
                } else if (opcode == 8) {
                    if (b.len == 1) { data.deinit(self.a); return error.protocol_error; };
                    self.close_code = if (b.len >= 2) (b[0] as u16) << 8 | b[1] else 1005;
                    self.got_close = true;
                    if (!self.sent_close) {
                        const code = self.close_code orelse 1000;
                        self.close(if (code == 1005) 1000 else code, "") catch {};
                    }
                    data.deinit(self.a);
                    return null;
                } else if (opcode != 10) {
                    data.deinit(self.a);
                    return error.protocol_error;
                }
                continue;
            }
            // 数据帧：第一片是文字 / 二进制，后面的是续片（0）
            if (opcode == 0) {
                if (kind == null) { data.deinit(self.a); return error.protocol_error; };
            } else if (opcode == 1 or opcode == 2) {
                if (kind != null) { data.deinit(self.a); return error.protocol_error; };
                kind = if (opcode == 1) .text else .binary;
            } else {
                data.deinit(self.a);
                return error.protocol_error;
            }
            if (len > self.max_message - data.items.len) { data.deinit(self.a); return error.message_too_large; };
            const start = data.items.len;
            data.ensure_capacity(self.a, start + (len as usize)) catch { data.deinit(self.a); return error.out_of_memory; };
            data.items = data.items.ptr[0 .. start + (len as usize)];
            self.read_full(data.items[start..]) catch |err| { data.deinit(self.a); return err; };
            if (masked) {
                for (start..data.items.len) |i| data.items[i] ^= mask[(i - start) & 3];
            }
            if (fin) break;
        }
        if (kind.? == .text and text.first_invalid(data.items) != null) { data.deinit(self.a); return error.bad_utf8; };
        const bytes = data.to_owned_slice(self.a) catch { data.deinit(self.a); return error.out_of_memory; };
        return .{ .kind = kind.?, .data = bytes };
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
    var input: List(u8) = .{};
    const mask = [4]u8{ 1, 2, 3, 4 };
    // 第一片 "Hel"（文字、没完）
    input.append_slice(a, &.{ 0x01, 0x83, 1, 2, 3, 4 }) catch |err| { input.deinit(a); return err; };
    for ("Hel", 0..) |c, i| (input.push(a, c ^ mask[i & 3]) catch |err| { input.deinit(a); return err; });
    // ping "p"
    input.append_slice(a, &.{ 0x89, 0x81, 1, 2, 3, 4, 'p' ^ 1 }) catch |err| { input.deinit(a); return err; };
    // 最后一片 "lo"
    input.append_slice(a, &.{ 0x80, 0x82, 1, 2, 3, 4 }) catch |err| { input.deinit(a); return err; };
    for ("lo", 0..) |c, i| (input.push(a, c ^ mask[i & 3]) catch |err| { input.deinit(a); return err; });
    // 300 个字节的二进制（16 位长度）
    input.append_slice(a, &.{ 0x82, 0x80 | 126, 0x01, 0x2c, 1, 2, 3, 4 }) catch |err| { input.deinit(a); return err; };
    for (0..300) |i| (input.push(a, #trunc(u8, i) ^ mask[i & 3]) catch |err| { input.deinit(a); return err; });
    // 关闭 1000
    input.append_slice(a, &.{ 0x88, 0x82, 1, 2, 3, 4, 0x03 ^ 1, 0xe8 ^ 2 }) catch |err| { input.deinit(a); return err; };
    var src = io.BytesReader.init(input.items);
    var out: List(u8) = .{};
    var w = io.ListWriter{ .list = &out, .a };
    var ws = WebSocket{ .a, .r = src.reader(), .w = w.writer(), .client = false };
    const m1 = (ws.receive() catch |err| { ws.deinit(); out.deinit(a); input.deinit(a); return err; }).?;
    #expect(m1.kind == .text and m1.data == "Hello") catch |err| { m1.deinit(a); ws.deinit(); out.deinit(a); input.deinit(a); return err; };
    const m2 = (ws.receive() catch |err| { m1.deinit(a); ws.deinit(); out.deinit(a); input.deinit(a); return err; }).?;
    const failed_with: ?anyerror = finish: {
        #expect(m2.kind == .binary and m2.data.len == 300 and m2.data[299] == #trunc(u8, 299)) catch |err| break :finish err;
        #expect((ws.receive() catch |err| break :finish err) == null and ws.close_code.? == 1000) catch |err| break :finish err;
        // 回的：pong "p"、关闭 1000（服务器发的不加掩码）
        #expect(out.items == "\x8a\x01p\x88\x02\x03\xe8") catch |err| break :finish err;
        break :finish null;
    };
    m2.deinit(a);
    m1.deinit(a);
    ws.deinit();
    out.deinit(a);
    input.deinit(a);
    if (failed_with) |failure| return failure;
}

test "WebSocket 的帧：客户端发的加掩码、64 位的长度；坏的帧报错" {
    const a = testing.allocator();
    var out: List(u8) = .{};
    var w = io.ListWriter{ .list = &out, .a };
    var src = io.BytesReader.init("");
    var ws = WebSocket{ .a, .r = src.reader(), .w = w.writer(), .client = true };
    var big: List(u8) = .{};
    for (0..70000) |i| (big.push(a, #trunc(u8, i * 7)) catch |err| { big.deinit(a); ws.deinit(); out.deinit(a); return err; });
    ws.send_binary(big.items) catch |err| { big.deinit(a); ws.deinit(); out.deinit(a); return err; };
    #expect(out.items[0] == 0x82 and out.items[1] == 0x80 | 127 and out.items.len == 2 + 8 + 4 + 70000) catch |err| { big.deinit(a); ws.deinit(); out.deinit(a); return err; };
    // 服务器一边读回来一样
    var src2 = io.BytesReader.init(out.items);
    var out2: List(u8) = .{};
    var w2 = io.ListWriter{ .list = &out2, .a };
    var server = WebSocket{ .a, .r = src2.reader(), .w = w2.writer(), .client = false };
    const m = (server.receive() catch |err| { server.deinit(); out2.deinit(a); big.deinit(a); ws.deinit(); out.deinit(a); return err; }).?;
    const failed_with: ?anyerror = finish: {
        #expect(m.data == big.items) catch |err| break :finish err;
        // 没加掩码的客户端帧、保留位、太长的控制帧、文字不是 UTF-8
        const bads = [_][]const u8{ "\x81\x01a", "\xc1\x81\x00\x00\x00\x00a", "\x89\xfe\x00\x7e\x00\x00\x00\x00", "\x81\x81\x00\x00\x00\x00\xff" };
        for (bads) |b| {
            var s3 = io.BytesReader.init(b);
            var ws3 = WebSocket{ .a, .r = s3.reader(), .w = w2.writer(), .client = false };
            #expect(if (ws3.receive()) |_| false else |_| true) catch |err| { ws3.deinit(); break :finish err; };
            ws3.deinit();
        }
        var key_out: [28]u8 = undefined;
        #expect(accept_key(&key_out, "dGhlIHNhbXBsZSBub25jZQ==") == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=") catch |err| break :finish err; // RFC 6455 第 1.3 节的例子
        break :finish null;
    };
    m.deinit(a);
    server.deinit();
    out2.deinit(a);
    big.deinit(a);
    ws.deinit();
    out.deinit(a);
    if (failed_with) |failure| return failure;
}

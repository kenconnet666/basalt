//*
事件流（SSE，text/event-stream；WHATWG HTML 第 9.2 节）：服务器一条条往这边推，连接一直开着。
写的那头是 Request.respond_events 给的 EventWriter；读的那头是 Response.events 给的 EventReader——大模型流着来的回答、
推送的通知都是它：

    const res = try client.fetch(url, .{ .method = .post, .body = question });
    defer res.deinit();
    var events = res.events(a);
    defer events.deinit();
    while (try events.next()) |e| {
        if (e.data == "[DONE]") break;
        …e.event 是哪种（没写是 "message"），e.data 是内容，都到下一次 next 为止…
    }

断了自己不重连（浏览器的 EventSource 会）：要接着来的，带上 last_id 再请求一次（头 Last-Event-ID）。
*//

import std.io;
import std.core.fmt;
import std.core.mem;
import std.core.collections.{RawList};
import .body.{BodyWriter};

/// 写的那头（Request.respond_events 给的）
pub const EventWriter = struct {
    w: *BodyWriter,

    /// 推一条：data 能有好几行；event 是哪种（那边 addEventListener 的名字），不写是 message
    pub fn send(self: *const EventWriter, data: []const u8, event: []const u8 = "") !void {
        if (event.len != 0) {
            try self.w.write("event: ");
            try self.w.write(event);
            try self.w.write("\n");
        }
        var it = data.split("\n");
        while (it.next()) |line| {
            try self.w.write("data: ");
            try self.w.write(line);
            try self.w.write("\n");
        }
        try self.w.write("\n");
        try self.w.flush();
    }

    /// 没东西也写一点：对面走了没有，写了才知道（隔十几秒一次，路上的代理也不会当它断了）
    pub fn ping(self: *const EventWriter) !void {
        try self.w.write(":\n\n");
        try self.w.flush();
    }
};

/// 收到的一条；字都到下一次 next 为止
pub const Event = struct {
    event: []const u8, // 哪种；没写是 "message"
    data: []const u8 // 几行 data 用换行接起来
};

/// 读的那头：包在一个 io.Reader 外面（Response.events 给）
@also_called("EventSource", "SseReader", "SSEClient", "EventStream")
pub const EventReader = struct {
    a: mem.Allocator,
    in: io.Reader,
    limit: usize = 16 << 20, // 一条最多多大：再大是 error.too_long
    last_id: RawList(u8) = .{}, // 最近一条写着的 id；断了再来时带上
    retry_ms: ?u64 = null, // 那边要求断了以后隔多久再来
    kind: RawList(u8) = .{},
    data: RawList(u8) = .{},
    held: RawList(u8) = .{}, // 读来了还没用的
    at: usize = 0,
    after_cr: bool = false, // 上一行以 \r 结束：紧跟着的 \n 是同一个换行
    begun: bool = false,

    @arena
    pub fn deinit(self: *EventReader) void {
        self.last_id.deinit(self.a);
        self.kind.deinit(self.a);
        self.data.deinit(self.a);
        self.held.deinit(self.a);
    }

    /// 下一条；那边关了是 null（没写完的半条不算）
    @until_next_call
    pub fn next(self: *EventReader) !?Event {
        self.kind.clear();
        self.data.clear();
        var any = false;
        while (try self.line()) |l| {
            if (l.len == 0) {
                if (any)
                    return .{
                        .event = if (self.kind.items.len == 0) "message" else self.kind.items,
                        .data = self.data.items
                    };
                self.kind.clear(); // 只写了 event 没有 data 的不算一条
                continue;
            }
            const colon = l.index_of(":") ?? l.len;
            const value = if (colon == l.len) "" else l[colon + 1 ..];
            const v = if (value.starts_with(" ")) value[1..] else value;
            switch (l[0..colon]) {
                "data" => {
                    if (any) self.data.push(self.a, '\n');
                    any = true;
                    self.data.append_slice(self.a, v);
                    if (self.data.items.len > self.limit) return error.too_long;
                },
                "event" => { self.kind.clear(); self.kind.append_slice(self.a, v); },
                "id" => if (v.index_of("\0") == null) { self.last_id.clear(); self.last_id.append_slice(self.a, v); },
                "retry" => self.retry_ms = fmt.parse_int(u64, v) catch self.retry_ms,
                else => {} // 冒号开头的是注释（保活的），别的不认识的不管
            }
        }
        return null;
    }

    // 一行，不带换行（\n、\r\n、单独的 \r 都算）；完了是 null
    fn line(self: *EventReader) !?[]const u8 {
        var from = self.at; // 从哪接着找换行
        while (true) {
            if (self.after_cr and self.at < self.held.items.len) {
                self.after_cr = false;
                if (self.held.items[self.at] == '\n') { self.at += 1; from = self.at; }
            }
            const seen = self.held.items;
            if (seen[from..].index_of_any("\r\n")) |k| {
                const l = seen[self.at .. from + k];
                self.after_cr = seen[from + k] == '\r';
                self.at = from + k + 1;
                return l;
            }
            if (seen.len - self.at > self.limit) return error.too_long;
            // 用过的扔掉，再读一截
            from = seen.len - self.at;
            mem.move(seen, seen[self.at..]);
            self.held.truncate(from);
            self.at = 0;
            self.held.ensure_capacity(self.a, from + 4096);
            const n = try self.in.read(self.held.items.ptr[from..self.held.cap]);
            if (n == 0) return null;
            self.held.items = self.held.items.ptr[0 .. from + n];
            if (!self.begun and self.held.items.len >= 3) { // 开头的 BOM
                self.begun = true;
                if (self.held.items.starts_with("\u{feff}")) self.at = 3;
                from = self.at;
            }
        }
    }
};

import std.core.testing;

// 一次只给 step 个字节的
test const Trickle = struct {
    text: []const u8,
    step: usize,

    pub fn read(self: *Trickle, buf: []u8) !usize {
        const n = #min(self.step, self.text.len, buf.len);
        mem.copy(buf[0..n], self.text[0..n]);
        self.text = self.text[n..];
        return n;
    }
};

test "读事件流：几行的 data、哪种、id、retry、注释、三种换行；切成几个字节来都一样，半条的不算" {
    const a = testing.allocator();
    const text = "\u{feff}: hi\n\ndata: one\n\nevent: note\r\nid: 7\r\ndata: two\r\ndata:lines\r\n\r\n"
        ++ "event: empty\n\ndata\rdata: \r\rretry: 1500\nretry: x\ndata:  sp\n\ndata: half\n";
    for step in [_]usize{ 1, 2, 3, 7, 4096 } {
        var t = Trickle{ .text, .step };
        var r = EventReader{ .a, .in = &t as io.Reader };
        defer r.deinit();
        for want in [_][2][]const u8{
            .{ "message", "one" },
            .{ "note", "two\nlines" },
            .{ "message", "\n" },
            .{ "message", " sp" }
        } {
            const e = (try r.next()).!;
            try #expect(e.event == want[0] and e.data == want[1]);
        }
        try #expect(try r.next() == null and r.last_id.items == "7" and r.retry_ms.! == 1500);
    }
}

test "一条太长是错，不一直往内存里攒" {
    var t = Trickle{ .text = "data: 0123456789012345678901234567890123456789\n\n", .step = 5 };
    var r = EventReader{ .a = testing.allocator(), .in = &t as io.Reader, .limit = 20 };
    defer r.deinit();
    try #expect_error(error.too_long, r.next());
}

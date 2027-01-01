//*
连接上的读写和正文的分帧（RFC 9112 第 6、7 节）：Input 是带缓冲的读（先读头、头后面多读进来的留给正文），
BodyReader 按 Content-Length / 分块 / 读到连接关为止读正文（自己是 io.Reader），BodyWriter 按长度或者分块写（自己是 io.Writer，最后 finish）。
分块的扩展忽略、尾部的头字段读掉不要（同 Go 和 Zig 的默认）。
*//

import std.compress;
import std.io;
import std.core.mem;
import .head.{Encoding};
import std.core.text.ascii;
import std.core.collections.{RawList};

// 连接上带缓冲的读：buf[start..end] 是读进来还没用的；buf[0..floor] 是当前的头（解析出来的切片指着它），
// 读正文时只挪它后面的，到读下一个头才放开
pub const Input = struct {
    r: io.Reader,
    buf: []u8,
    start: usize = 0,
    end: usize = 0,
    floor: usize = 0,
    eof: bool = false,

    // 读一个头（到空行为止，含空行）：返回指在 buf 里的那段，到下一次 read_head 之前有效。连接一个字节都没来就关了是 null；
    // 头比缓冲大是 head_too_large；读到一半关了是 truncated
    @until_next_call
    pub fn read_head(self: *Input) !?[]const u8 {
        self.floor = 0;
        self.compact();
        var scanned: usize = 0;
        while (true) {
            const have = self.buf[self.start..self.end];
            // 找空行：\n\n 或者 \n\r\n
            var i = if (scanned > 2) scanned - 2 else 0;
            while (have[i..].index_of_byte('\n')) |k| {
                const nl = i + k;
                if (nl + 1 < have.len and have[nl + 1] == '\n') return self.take(nl + 2);
                if (nl + 2 < have.len and have[nl + 1] == '\r' and have[nl + 2] == '\n') return self.take(nl + 3);
                i = nl + 1;
            }
            scanned = have.len;
            if (self.end == self.buf.len) return error.head_too_large;
            if (!(try self.fill())) {
                if (self.end == self.start) return null;
                // 请求之间多余的空行不算半个头
                if (have.trim("\r\n").len == 0) return null;
                return error.truncated;
            }
        }
    }

    fn take(self: *Input, n: usize) []const u8 {
        const out = self.buf[self.start .. self.start + n];
        self.start += n;
        self.floor = self.start;
        return out;
    }

    // 没用的挪到 floor（头的后面）
    fn compact(self: *Input) void {
        if (self.start == self.floor) return;
        const n = self.end - self.start;
        mem.copy_forwards(self.buf[self.floor .. self.floor + n], self.buf[self.start..self.end]);
        self.start = self.floor;
        self.end = self.floor + n;
    }

    // 往缓冲后面读一些；连接关了是假
    fn fill(self: *Input) !bool {
        if (self.eof) return false;
        const n = self.r.read(self.buf[self.end..]) catch return error.read_failed;
        if (n == 0) {
            self.eof = true;
            return false;
        }
        self.end += n;
        return true;
    }

    // 最多 out.len 个：先给缓冲里的，空了再读；0 是连接关了
    pub fn read(self: *Input, out: []u8) !usize {
        if (self.start == self.end) {
            self.start = self.floor;
            self.end = self.floor;
            // 要的比缓冲剩下的地方多：直接读进 out（大的正文少拷一遍；头占满了缓冲时也读得了）
            if (out.len >= self.buf.len - self.floor) {
                if (self.eof) return 0;
                const n = self.r.read(out) catch return error.read_failed;
                if (n == 0) self.eof = true;
                return n;
            }
            if (!(try self.fill())) return 0;
        }
        const n = #min(out.len, self.end - self.start);
        mem.copy(out[0..n], self.buf[self.start .. self.start + n]);
        self.start += n;
        return n;
    }

    // 一行（不含行尾，最多 limit 个字节），分块的长度行、尾部用
    fn read_line(self: *Input, limit: usize) ![]const u8 {
        self.compact();
        var from: usize = 0;
        while (true) {
            if (self.buf[self.start + from .. self.end].index_of_byte('\n')) |k| {
                const nl = self.start + from + k;
                var line = self.buf[self.start..nl];
                self.start = nl + 1;
                if (line.len > 0 and line[^1] == '\r') line = line[0..^1];
                return line;
            }
            from = self.end - self.start;
            if (from > limit or self.end == self.buf.len) return error.bad_chunk;
            if (!(try self.fill())) return error.truncated;
        }
    }
};

pub const Framing = enum { none, length, chunked, until_close };

// 正文：按分帧读，自己是 io.Reader；出错时 read 报 read_failed，原因在 failure
pub const BodyReader = struct {
    in: *Input,
    framing: Framing,
    left: u64 = 0, // length：还剩多少；chunked：这一块还剩多少
    done: bool = false,
    failure: ?anyerror = null,

    pub fn init(in: *Input, framing: Framing, length: u64) BodyReader {
        return .{ .in, .framing, .left = length, .done = framing == .none or (framing == .length and length == 0) };
    }

    pub fn reader(self: *BodyReader) io.Reader {
        return self as io.Reader;
    }

    pub fn read(self: *BodyReader, out: []u8) !usize {
        if (self.failure != null) return error.read_failed;
        return self.next(out) catch |e| {
            self.failure = e;
            return if (e == error.out_of_memory) error.out_of_memory else error.read_failed;
        };
    }

    fn next(self: *BodyReader, out: []u8) !usize {
        if (self.done or out.len == 0) return 0;
        switch (self.framing) {
            .none => return 0,
            .until_close => {
                const n = try self.in.read(out);
                if (n == 0) self.done = true;
                return n;
            },
            .length => {
                const n = try self.in.read(out[0 .. #min(out.len as u64, self.left) as usize]);
                if (n == 0) return error.truncated;
                self.left -= n;
                if (self.left == 0) self.done = true;
                return n;
            },
            .chunked => {
                if (self.left == 0) {
                    try self.chunk_header();
                    if (self.done) return 0;
                }
                const n = try self.in.read(out[0 .. #min(out.len as u64, self.left) as usize]);
                if (n == 0) return error.truncated;
                self.left -= n;
                if (self.left == 0) {
                    // 块后面的 CRLF
                    if ((try self.in.read_line(2)).len != 0) return error.bad_chunk;
                }
                return n;
            },
        }
    }

    // 下一块的长度行；长度 0 是最后一块：读掉尾部的头字段
    fn chunk_header(self: *BodyReader) !void {
        const line = try self.in.read_line(4096);
        const semi = line.index_of_byte(';') ?? line.len;
        const digits = line[0..semi].trim(" \t");
        if (digits.len == 0 or digits.len > 15) return error.bad_chunk;
        var n: u64 = 0;
        for c in digits {
            const d = (ascii.hex_value(c) ?? return error.bad_chunk) as u64;
            n = n * 16 + d;
        }
        if (n == 0) {
            while ((try self.in.read_line(8192)).len != 0) {}
            self.done = true;
            return;
        }
        self.left = n;
    }

    // 剩下的读掉（最多 limit 个字节）：读完了是真
    pub fn drain(self: *BodyReader, limit: u64) bool {
        var buf: [4096]u8 = undefined;
        var total: u64 = 0;
        while (!self.done) {
            const n = self.next(&buf) catch return false;
            if (n == 0) break;
            total += n;
            if (total > limit) return false;
        }
        return self.failure == null;
    }

    // 剩下的全读进一块新分配的内存（超过 limit 是 body_too_large：对面说了多长的，一个字节都不收就知道）
    pub fn read_all(self: *BodyReader, a: mem.Allocator, limit: usize = 16 << 20) ![]u8 {
        var list: RawList(u8) = .{};
        errdefer list.deinit(a);
        if (self.framing == .length) {
            if (self.left > limit as u64) return error.body_too_large;
            list.ensure_capacity(a, #min(self.left, 1 << 20) as usize); // 先信一兆：说得再大，也等真收到了才接着要
        }
        while (!self.done) {
            if (list.cap == list.items.len) list.ensure_capacity(a, list.items.len + 16384);
            const n = self.next(list.items.ptr[list.items.len..list.cap]) catch |e| {
                self.failure = e;
                return e;
            };
            if (n == 0) break;
            list.items = list.items.ptr[0 .. list.items.len + n];
            if (list.items.len > limit) return error.body_too_large;
        }
        return list.to_owned_slice(a);
    }
};

// 正文的写：length 写够长度（多了、少了都是错），chunked 每次 write 一块、finish 写最后的 0 块，
// until_close 原样写（写完关连接），none 什么都不写（HEAD 的响应、204、304）
/// 流着发的正文边写边压：压好的交给 body 照分块发
pub const Squeeze = struct {
    body: *BodyWriter,
    way: union(enum) { gzip: compress.Compressor, zstd: compress.zstd.Compressor },

    /// 从 a 分配（请求的区），gzip 还是 zstd 看 how
    pub fn create(@arena a: mem.Allocator, body: *BodyWriter, how: Encoding) *Squeeze {
        const self = mem.create(a, Squeeze);
        self.body = body;
        const out = &self.body.raw;
        out.* = .{ .body = body };
        self.way = if (how == .zstd) .{ .zstd = compress.zstd.Compressor.init(a, out.writer(), .{}) }
            else .{ .gzip = compress.Compressor.init(a, out.writer(), .{ .container = .gzip }) };
        return self;
    }

    fn write(self: *Squeeze, data: []const u8) !void {
        return switch (self.way) { .gzip => |*z| z.write(data), .zstd => |*z| z.write(data) };
    }

    fn flush(self: *Squeeze) !void {
        return switch (self.way) { .gzip => |*z| z.flush(), .zstd => |*z| z.flush() };
    }

    fn finish(self: *Squeeze) !void {
        return switch (self.way) { .gzip => |*z| z.finish(), .zstd => |*z| z.finish() };
    }
};

// 压好的往哪写：跳过压缩，直接照 framing 发
const RawBody = struct {
    body: ?*BodyWriter = null,

    pub fn write(self: *RawBody, data: []const u8) !void {
        return self.body.!.send(data);
    }

    fn writer(self: *RawBody) io.Writer {
        return self as io.Writer;
    }
};

/// 拼成一块再发的最多多大：拷几十 KB 是几微秒，多一次系统调用（对面多醒一次）贵得多
pub const pack_most: usize = 64 << 10;

pub const BodyWriter = struct {
    raw: RawBody = .{},
    w: io.Writer,
    framing: Framing,
    left: u64 = 0,
    finished: bool = false,
    squeeze: ?*Squeeze = null, // 给了：写进来的先压，压好的再照 framing 发
    hold: [2048]u8 = undefined, // 分块的：零碎的先攒着，不然一小段就是一个分块（一段插值能有七八个）
    held: usize = 0,
    pack: ?io.ListWriter = null, // 给了：不太大的分块（长度行、数据、换行）先在这里拼好，一次发出去

    pub fn writer(self: *BodyWriter) io.Writer {
        return self as io.Writer;
    }

    pub fn write(self: *BodyWriter, data: []const u8) !void {
        if (self.finished) return error.write_failed;
        if (data.len == 0) return;
        if (self.squeeze) |z| return z.write(data);
        return self.send(data);
    }

    // 照 framing 发出去
    fn send(self: *BodyWriter, data: []const u8) !void {
        switch (self.framing) {
            .none => {},
            .length => {
                if (data.len > self.left) return error.write_failed;
                self.left -= data.len;
                try self.w.write(data);
            },
            .chunked => {
                if (self.held + data.len > self.hold.len) try self.let_out();
                if (data.len > self.hold.len / 2) return self.chunk(data);
                mem.copy(self.hold[self.held..], data);
                self.held += data.len;
            },
            .until_close => try self.w.write(data),
        }
    }

    // 攒着的当一个分块发
    fn let_out(self: *BodyWriter) !void {
        if (self.held == 0) return;
        const n = self.held;
        self.held = 0;
        try self.chunk(self.hold[0..n]);
    }

    fn chunk(self: *BodyWriter, data: []const u8) !void {
        if (self.pack) |*p| if (data.len >= 4096 and data.len <= pack_most) { // 再小的本来就攒在 w 的缓冲里
            p.list.clear();
            try p.writer().print($"{data.len:x}\r\n");
            try p.write(data);
            try p.write("\r\n");
            return self.w.write(p.list.items);
        };
        try self.w.print($"{data.len:x}\r\n");
        try self.w.write(data);
        try self.w.write("\r\n");
    }

    pub fn flush(self: *BodyWriter) !void {
        if (self.squeeze) |z| try z.flush(); // 压着的也推出去：对面马上看得到前面写的
        try self.let_out();
        return self.w.flush();
    }

    // 写完了：分块的写最后的 0 块；按长度的没写够是错
    pub fn finish(self: *BodyWriter) !void {
        if (self.finished) return;
        if (self.squeeze) |z| try z.finish();
        try self.let_out();
        self.finished = true;
        if (self.framing == .chunked) (try self.w.write("0\r\n\r\n"));
        if (self.framing == .length and self.left != 0) return error.write_failed;
        try self.w.flush();
    }
};

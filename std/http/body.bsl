//*
连接上的读写和正文的分帧（RFC 9112 第 6、7 节）：Input 是带缓冲的读（先读头、头后面多读进来的留给正文），
BodyReader 按 Content-Length / 分块 / 读到连接关为止读正文（自己是 io.Reader），BodyWriter 按长度或者分块写（自己是 io.Writer，最后 finish）。
分块的扩展忽略、尾部的头字段读掉不要（同 Go 和 Zig 的默认）。
*//

import std.io;
import std.core.mem;
import std.core.text.ascii;
import std.core.collections.{List};
import .head.{Error};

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
    pub fn read_head(self: *Input) Error!?[]const u8 {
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
            if (!(self.fill() catch |err| return err)) {
                if (self.end == self.start) return null;
                // 请求之间多余的空行不算半个头
                if (have.trim_chars("\r\n").len == 0) return null;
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
    fn fill(self: *Input) Error!bool {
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
    pub fn read(self: *Input, out: []u8) Error!usize {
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
            if (!(self.fill() catch |err| return err)) return 0;
        }
        const n = #min(out.len, self.end - self.start);
        mem.copy(out[0..n], self.buf[self.start .. self.start + n]);
        self.start += n;
        return n;
    }

    // 一行（不含行尾，最多 limit 个字节），分块的长度行、尾部用
    fn read_line(self: *Input, limit: usize) Error![]const u8 {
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
            if (!(self.fill() catch |err| return err)) return error.truncated;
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
    failure: ?Error = null,

    pub fn init(in: *Input, framing: Framing, length: u64) BodyReader {
        return .{ .in, .framing, .left = length, .done = framing == .none or (framing == .length and length == 0) };
    }

    pub fn reader(self: *BodyReader) io.Reader {
        return self as io.Reader;
    }

    pub fn read(self: *BodyReader, out: []u8) io.Error!usize {
        if (self.failure != null) return error.read_failed;
        return self.next(out) catch |e| {
            self.failure = e;
            return if (e == error.out_of_memory) error.out_of_memory else error.read_failed;
        };
    }

    fn next(self: *BodyReader, out: []u8) Error!usize {
        if (self.done or out.len == 0) return 0;
        switch (self.framing) {
            .none => return 0,
            .until_close => {
                const n = self.in.read(out) catch |err| return err;
                if (n == 0) self.done = true;
                return n;
            },
            .length => {
                const n = self.in.read(out[0 .. #min(out.len as u64, self.left) as usize]) catch |err| return err;
                if (n == 0) return error.truncated;
                self.left -= n;
                if (self.left == 0) self.done = true;
                return n;
            },
            .chunked => {
                if (self.left == 0) {
                    self.chunk_header() catch |err| return err;
                    if (self.done) return 0;
                }
                const n = self.in.read(out[0 .. #min(out.len as u64, self.left) as usize]) catch |err| return err;
                if (n == 0) return error.truncated;
                self.left -= n;
                if (self.left == 0) {
                    // 块后面的 CRLF
                    if ((self.in.read_line(2) catch |err| return err).len != 0) return error.bad_chunk;
                }
                return n;
            },
        }
    }

    // 下一块的长度行；长度 0 是最后一块：读掉尾部的头字段
    fn chunk_header(self: *BodyReader) Error!void {
        const line = self.in.read_line(4096) catch |err| return err;
        const semi = line.index_of_byte(';') orelse line.len;
        const digits = line[0..semi].trim_chars(" \t");
        if (digits.len == 0 or digits.len > 15) return error.bad_chunk;
        var n: u64 = 0;
        for (digits) |c| {
            const d = (ascii.hex_value(c) orelse return error.bad_chunk) as u64;
            n = n * 16 + d;
        }
        if (n == 0) {
            while ((self.in.read_line(8192) catch |err| return err).len != 0) {}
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

    // 剩下的全读进一块新分配的内存（超过 limit 是 body_too_large）
    pub fn read_all(self: *BodyReader, a: mem.Allocator, limit: usize) Error![]u8 {
        var list: List(u8) = .{};
        const outcome: Error![]u8 = finish_value: {
            while (true) {
                list.ensure_capacity(a, list.items.len + 16384) catch break :finish_value error.out_of_memory;
                const n = self.next(list.items.ptr[list.items.len..list.cap]) catch |e| {
                    self.failure = e;
                    break :finish_value e;
                };
                if (n == 0) break;
                list.items = list.items.ptr[0 .. list.items.len + n];
                if (list.items.len > limit) break :finish_value error.body_too_large;
            }
            break :finish_value list.to_owned_slice(a) catch break :finish_value error.out_of_memory;
        };
        if (outcome) |_| {} else |_| { list.deinit(a); }
        return outcome;
    }
};

// 正文的写：length 写够长度（多了、少了都是错），chunked 每次 write 一块、finish 写最后的 0 块，
// until_close 原样写（写完关连接），none 什么都不写（HEAD 的响应、204、304）
pub const BodyWriter = struct {
    w: io.Writer,
    framing: Framing,
    left: u64 = 0,
    finished: bool = false,

    pub fn writer(self: *BodyWriter) io.Writer {
        return self as io.Writer;
    }

    pub fn write(self: *BodyWriter, data: []const u8) io.Error!void {
        if (self.finished) return error.write_failed;
        if (data.len == 0) return;
        switch (self.framing) {
            .none => {},
            .length => {
                if (data.len > self.left) return error.write_failed;
                self.left -= data.len;
                self.w.write(data) catch |err| return err;
            },
            .chunked => {
                var hex: [16]u8 = undefined;
                var i: usize = hex.len;
                var n = data.len;
                while (true) {
                    i -= 1;
                    hex[i] = "0123456789abcdef"[n & 15];
                    n >>= 4;
                    if (n == 0) break;
                }
                self.w.write(hex[i..]) catch |err| return err;
                self.w.write("\r\n") catch |err| return err;
                self.w.write(data) catch |err| return err;
                self.w.write("\r\n") catch |err| return err;
            },
            .until_close => self.w.write(data) catch |err| return err,
        }
    }

    pub fn flush(self: *BodyWriter) io.Error!void {
        return self.w.flush();
    }

    // 写完了：分块的写最后的 0 块；按长度的没写够是错
    pub fn finish(self: *BodyWriter) io.Error!void {
        if (self.finished) return;
        self.finished = true;
        if (self.framing == .chunked) (self.w.write("0\r\n\r\n") catch |err| return err);
        if (self.framing == .length and self.left != 0) return error.write_failed;
        self.w.flush() catch |err| return err;
    }
};
